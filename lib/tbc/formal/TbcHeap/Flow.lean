import TbcHeap.BoxInt
import TbcHeap.Exec

/-!
# Runs of a lowered function, a step at a time

The kits the proofs of `String` built in each file, made public for the proofs of the members that
follow: `Reach` and `Fin`, runs that reach a state or end; `Fr` and its steps for a function whose callees
change nothing below them (`Untouched`); and, for one whose callees write, the steps of a frame `F fn L b i`
under `Inv`, whose `KeepsOut` names the objects the function owns.
-/

namespace TbcHeap.Flow

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

def Reach (P : Program) (o : Oracle) (s s' : State) : Prop := ∃ n, P.run o n s = s'

theorem Reach.one {P : Program} {o : Oracle} {s s' : State} (h : P.step o s = s') : Reach P o s s' := ⟨1, h⟩

theorem Reach.refl {P : Program} {o : Oracle} (s : State) : Reach P o s s := ⟨0, rfl⟩

theorem Reach.trans {P : Program} {o : Oracle} {s s' s'' : State} (h : Reach P o s s') (h' : Reach P o s' s'') :
    Reach P o s s'' := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨b, hb⟩ := h'
  exact ⟨a + b, by rw [run_add, ha, hb]⟩

theorem Reach.step {P : Program} {o : Oracle} {s s' s'' : State} (h : Reach P o s s') (h' : P.step o s' = s'') :
    Reach P o s s'' := h.trans (Reach.one h')

/-- Every run from `s` ends, as `post` says. -/
def Fin (P : Program) (o : Oracle) (s : State) (post : Outcome → Mem → Prop) : Prop :=
  ∃ n r, (P.run o n s).Ends r ∧ post r (P.run o n s).mem

theorem Fin.of_run {P : Program} {o : Oracle} {s s' : State} {post : Outcome → Mem → Prop} {n : Nat}
    (h : P.run o n s = s') (f : Fin P o s' post) : Fin P o s post := by
  obtain ⟨a, r, e, p⟩ := f
  exact ⟨n + a, r, by rw [run_add, h]; exact e, by rw [run_add, h]; exact p⟩

theorem Reach.fin {P : Program} {o : Oracle} {s s' : State} {post : Outcome → Mem → Prop} (h : Reach P o s s')
    (f : Fin P o s' post) : Fin P o s post := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨n, r, e, p⟩ := f
  exact ⟨a + n, r, by rw [run_add, ha]; exact e, by rw [run_add, ha]; exact p⟩

theorem Reach.done {P : Program} {o : Oracle} {s s' : State} {r : Outcome} {post : Outcome → Mem → Prop}
    (h : Reach P o s s') (e : s'.Ends r) (hp : post r s'.mem) : Fin P o s post :=
  h.fin ⟨0, r, e, hp⟩

theorem Fin.mono {P : Program} {o : Oracle} {s : State} {post post' : Outcome → Mem → Prop}
    (f : Fin P o s post) (w : ∀ r m', post r m' → post' r m') : Fin P o s post' :=
  let ⟨n, r, e, p⟩ := f; ⟨n, r, e, w r _ p⟩

theorem Fin.step {P : Program} {o : Oracle} {s s' : State} {post : Outcome → Mem → Prop} (h : P.step o s = s')
    (f : Fin P o s' post) : Fin P o s post := (Reach.one h).fin f

theorem Fin.done {P : Program} {o : Oracle} {s : State} {r : Outcome} {post : Outcome → Mem → Prop}
    (e : s.Ends r) (hp : post r s.mem) : Fin P o s post := ⟨0, r, e, hp⟩

theorem tmono {P : Program} {f : Func} {pre : Mem → List Value → Prop}
    {post post' : Mem → List Value → Outcome → Mem → Prop} (h : Triple P f pre post)
    (w : ∀ m vs r m', pre m vs → post m vs r m' → post' m vs r m') : Triple P f pre post' :=
  fun o m vs k hp => let ⟨n, r, e, q⟩ := h o m vs k hp; ⟨n, r, e, w _ _ _ _ hp q⟩

/-- A function that returns a value `Q` describes and changes nothing below the call. -/
def UPost (Q : Mem → Value → Prop) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => Q m v ∧ Untouched m m'
  | _, _ => False

theorem _root_.TbcHeap.Untouched.loads {m m' : Mem} (h : Untouched m m') : Loads m m' :=
  Loads.of_all (KeepsAll.of_blocks h.low) h.fresh h.next h.gone

/-- A frame entered from `M`, at `m`, its locals `l`: `Inv`, and every block below `M.next` as it was. -/
structure Fr (M m : Mem) (l : List Nat) : Prop where
  inv : Inv [] (fun _ => False) M m l
  low : ∀ b, b < M.next → m.blocks b = M.blocks b

theorem Fr.enter {f : Func} {vs : List Value} {M : Mem} (fresh : M.Fresh) :
    Fr M (M.allocLocals f.locals vs).1 (entry f M).locals :=
  ⟨Inv.enter fresh, fun _ lt => enter_low lt⟩

theorem Fr.rd {M m : Mem} {l : List Nat} {b : Nat} (F : Fr M m l) (lt : b < M.next) (o : Nat) (tg : Tag)
    (ty : MemTy) : m.read (.ptr b o tg) ty = M.read (.ptr b o tg) ty :=
  read_of_block_eq (F.low b lt) o tg ty

/-- `live x`: a fresh block for `x`; the other locals as they were. -/
theorem live_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {fr : Frame} {x b0 : Nat} {ty : MemTy}
    (F : Fr M m fr.locals) (hs : fr.stmt? = some (.live x)) (h0 : fr.locals[x]? = some b0)
    (ht : fr.func.locals[x]? = some (.val ty)) :
    ∃ m', P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m', made := k, stack := [{ fr with locals := fr.locals.set x m.next }.next], status := .running } ∧
      Fr M m' ({ fr with locals := fr.locals.set x m.next }.next).locals ∧
      Slot m' { fr with locals := fr.locals.set x m.next }.next x m.next ty ∧ m'.next = m.next + 1 ∧
      (∀ x' b' ty' v', x' ≠ x → b' ≠ b0 → b' ≠ m.next → Val m fr x' b' ty' v' →
        Val m' { fr with locals := fr.locals.set x m.next }.next x' b' ty' v') ∧
      (∀ x' b' ty', x' ≠ x → b' ≠ b0 → b' ≠ m.next → Slot m fr x' b' ty' →
        Slot m' { fr with locals := fr.locals.set x m.next }.next x' b' ty') := by
  have hb0 : M.next ≤ b0 := F.inv.above b0 (List.mem_of_getElem? h0)
  have hn : M.next ≤ m.next := F.inv.next
  refine ⟨_, step_live hs h0 ht, ⟨F.inv.live h0 _, fun b lt => ?_⟩, live_slot h0 ht, by simp,
    fun _ _ _ _ ne nb nn v => v.live ne nb nn, fun _ _ _ ne nb nn v => v.live ne nb nn⟩
  rw [Mem.alloc_other _ _ (by simp; omega), Mem.endBlock_other _ (by omega)]
  exact F.low b lt

/-- `x := rv`, an rvalue that changes nothing. -/
theorem assign_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {l : List Nat} {fr : Frame} {x b : Nat}
    {ty : MemTy} {rv : Rvalue} {v : Value} (F : Fr M m l) (S : Slot m fr x b ty) (hb : M.next ≤ b)
    (hs : fr.stmt? = some (.assign (.var x) rv)) (hr : m.rvalue fr rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m', made := k, stack := [fr.next], status := .running } ∧
      Fr M m' l ∧ Val m' fr.next x b ty v ∧ m'.next = m.next ∧
      (∀ x' b' ty' v', b' ≠ b → Val m fr x' b' ty' v' → Val m' fr.next x' b' ty' v') ∧
      (∀ x' b' ty', b' ≠ b → Slot m fr x' b' ty' → Slot m' fr.next x' b' ty') := by
  obtain ⟨m', hw, v', o', n', f', a'⟩ := S.store adm
  exact ⟨m', step_stmt hs (fun _ _ _ h => by cases h) (exec_assign hr hw),
    ⟨F.inv.local_ (fun b' lt => o' b' (by omega)) (f' F.inv.fresh) a' (by omega),
      fun b' lt => by rw [o' b' (by omega)]; exact F.low b' lt⟩,
    v'.next, n', fun _ _ _ _ ne w => (w.of_block_eq (o' _ ne)).next, fun _ _ _ ne w => (w.of_block_eq (o' _ ne)).next⟩

/-- Back from a call that changed nothing below it, its value into `x`. -/
theorem resume_step {P : Program} {o : Oracle} {k : Nat} {M m m' : Mem} {l : List Nat} {fr : Frame}
    {x b : Nat} {ty : MemTy} {g : String} {args : List Operand} {v : Value} (F : Fr M m l) (u : Untouched m m')
    (S : Slot m fr x b ty) (blt : b < m.next) (hb : M.next ≤ b)
    (hs : fr.stmt? = some (.call (some (.var x)) g args)) (adm : ty.admits v = true) :
    ∃ m'', P.step o { mem := m', made := k, stack := [fr], status := .ret (some v) } =
        { mem := m'', made := k, stack := [fr.next], status := .running } ∧
      Fr M m'' l ∧ Val m'' fr.next x b ty v ∧ m.next ≤ m''.next ∧
      (∀ x' b' ty' v', b' < m.next → b' ≠ b → Val m fr x' b' ty' v' → Val m'' fr.next x' b' ty' v') ∧
      (∀ x' b' ty', b' < m.next → b' ≠ b → Slot m fr x' b' ty' → Slot m'' fr.next x' b' ty') := by
  have hn : M.next ≤ m.next := F.inv.next
  have un := u.next
  obtain ⟨m'', hw, v', o', n', f', a'⟩ := (S.of_block_eq (u.low b blt)).store adm
  refine ⟨m'', step_resume_some hs hw, ⟨(F.inv.call (KeepsOut.of_eq u.low) u.gone u.fresh u.next).local_
    (fun b' lt => o' b' (by omega)) (f' u.fresh) a' (by omega), fun b' lt => ?_⟩, v'.next, by omega,
    fun _ _ _ _ lt ne w => ((w.of_block_eq (u.low _ lt)).of_block_eq (o' _ ne)).next,
    fun _ _ _ lt ne w => ((w.of_block_eq (u.low _ lt)).of_block_eq (o' _ ne)).next⟩
  rw [o' b' (by omega), u.low b' (by omega)]; exact F.low b' lt

/-- A call of a function whose triple changes nothing below it. -/
theorem call_u {P : Program} {o : Oracle} {k : Nat} {m : Mem} {fr : Frame} {dest : Option Place} {g : String}
    {args : List Operand} {f : Func} {vs : List Value} {pre : Mem → List Value → Prop} {Q : Mem → Value → Prop}
    (spec : Triple P f pre (UPost Q)) (hs : fr.stmt? = some (.call dest g args)) (ev : m.operands fr args = .ok (m, vs))
    (found : P.find g = some f) (hp : pre m vs) :
    ∃ v m' k', Q m v ∧ Untouched m m' ∧ Reach P o { mem := m, made := k, stack := [fr], status := .running }
      { mem := m', made := k', stack := [fr], status := .ret (some v) } := by
  obtain ⟨n, r, m', hq, ha⟩ := call_rule (o := o) (s := { mem := m, made := k, stack := [fr], status := .running })
    spec rfl rfl hs ev found hp
  cases r with
  | ret rv =>
    cases rv with
    | none => exact hq.elim
    | some v =>
      obtain ⟨k', e⟩ := ha.ret_ex
      exact ⟨v, m', k', hq.1, hq.2, n, e⟩
  | trap => exact hq.elim
  | unwind _ => exact hq.elim

theorem branch_step {P : Program} {o : Oracle} {k : Nat} {m : Mem} {fr : Frame} {x b : Nat} {ty : MemTy}
    {c : Bool} {yes no : Label} (hv : Val m fr x b ty (.int (if c then 1 else 0)))
    (ht : fr.term? = some (.branch (.copy (.var x)) yes no)) :
    P.step o { mem := m, made := k, stack := [fr], status := .running } =
      { mem := m, made := k, stack := [fr.jump (cond c yes no)], status := .running } := by
  rw [step_branch' ht hv.int]; cases c <;> rfl

theorem ret_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {fr : Frame} {x b : Nat} {ty : MemTy}
    {v : Value} (F : Fr M m fr.locals) (hv : Val m fr x b ty v) (ht : fr.term? = some (.ret (some (.copy (.var x))))) :
    P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m.release fr, made := k, stack := [], status := .ret (some v) } ∧ Untouched M (m.release fr) :=
  ⟨step_ret' ht hv.operand, Untouched.release F.low F.inv.fresh F.inv.next F.inv.conf F.inv.above⟩

/-- A field of the object a pointer local points to, in a block reached only through its root. -/
theorem op_at {m : Mem} {fr : Frame} {x b pb o k : Nat} {ty : MemTy} {v : Value}
    (hv : Val m fr x b .ptr (.ptr pb o 0)) (own : m.Own pb) (hr : m.read (.ptr pb (o + k) 0) ty = some v) :
    m.operand fr (.copy (.«at» x k ty)) = .ok (m, v) :=
  operand_at hv.loc hv.own hv.read (offset_of_read (by rw [hr]; simp)) (load_own own hr)

theorem operands_nil {m : Mem} {fr : Frame} : m.operands fr [] = .ok (m, []) := rfl

theorem operands_cons {m : Mem} {fr : Frame} {a : Operand} {as : List Operand} {v : Value} {vs : List Value}
    (ha : m.operand fr a = .ok (m, v)) (hs : m.operands fr as = .ok (m, vs)) : m.operands fr (a :: as) = .ok (m, v :: vs) := by
  simp only [Mem.operands, ha, hs, Res.ok_bind, Res.pure_eq]

theorem wrap64 {a : Nat} (ha : a < 2 ^ 64) : (⟨64, false⟩ : IntTy).wrap a = a := by
  simp only [IntTy.wrap, Bool.false_eq_true, ite_false]
  exact Int.emod_eq_of_lt (by omega) (by omega)

theorem holds64 {a : Nat} (ha : a < 2 ^ 64) : (u64 : MemTy).admits (.int a) = true := by
  simp [MemTy.admits, IntTy.holds]; omega

/-- What a `std::size_t` reads is below `2 ^ 64`. -/
theorem u64_lt {m : Mem} {p : Value} {n : Nat} (h : m.read p u64 = some (.int n)) : n < 2 ^ 64 := by
  have := read_holds h
  simp [TbcCore.IntTy.holds] at this
  omega


/-- A frame of `fn` at block `b`, statement `i`, its locals `L`. -/
abbrev F (fn : Func) (L : List Nat) (b i : Nat) : Frame :=
  { func := fn, locals := L, block := b, index := i, exn := none }

/-- That frame alone on the stack, running. -/
abbrev St (m : Mem) (k : Nat) (fr : Frame) : State := { mem := m, made := k, stack := [fr], status := .running }

/-! ## Locals -/

/-- A local into another frame of `push` with its block, a block that did not change. -/
theorem vmv {m m' : Mem} {L L' : List Nat} {fn : Func} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    (h : Val m (F fn L b i) y c ty v) (hL : L'[y]? = L[y]?) (e : m'.blocks c = m.blocks c) : Val m' (F fn L' b' i') y c ty v :=
  ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩,
    by rw [read_of_block_eq e]; exact h.read⟩

/-- ... across what keeps every object below `N`. -/
theorem vmvK {N : Nat} {m m' : Mem} {L L' : List Nat} {fn : Func} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    (h : Val m (F fn L b i) y c ty v) (hL : L'[y]? = L[y]?) (k : KeepsAll N m m') (lt : c < N) : Val m' (F fn L' b' i') y c ty v :=
  ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, (k .null 0).own c lt h.own,
    ((k .null 0).root c _ lt h.own.root).2.1.trans h.size⟩,
    by rw [(k .null 0).read c 0 0 ty lt fun _ _ _ e => by cases e]; exact h.read⟩

theorem smvK {N : Nat} {m m' : Mem} {L : List Nat} {fn : Func} {b i b' i' y c : Nat} {ty : MemTy}
    (h : Slot m (F fn L b i) y c ty) (k : KeepsAll N m m') (lt : c < N) : Slot m' (F fn L b' i') y c ty :=
  ⟨h.loc, (k .null 0).own c lt h.own, ((k .null 0).root c _ lt h.own.root).2.1.trans h.size⟩

theorem loads_all {m m' : Mem} (l : Loads m m') : KeepsAll m.next m m' := fun p n => l.keeps p n

theorem store_next {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') :
    m'.next = m.next := by
  obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok h; rfl

theorem live_eq (m : Mem) (b0 w : Nat) :
    ∀ c, c ≠ b0 → c ≠ m.next → ((m.endBlock b0).alloc (Blk.fresh .«local» w)).blocks c = m.blocks c :=
  fun c n1 n2 => by rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]

/-- ... across a call's `KeepsOut` that leaves it. -/
theorem vmvO {N : Nat} {m m' : Mem} {L L' : List Nat} {fn : Func} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    {own : Nat → Prop} (h : Val m (F fn L b i) y c ty v) (hL : L'[y]? = L[y]?) (k : KeepsOut N m m' [] own) (lt : c < N)
    (no : ¬own c) : Val m' (F fn L' b' i') y c ty v :=
  ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, k.owned c lt no h.own,
    (k.root c _ lt no h.own.root).2.1.trans h.size⟩, by rw [k.read c 0 0 ty lt no (by simp)]; exact h.read⟩

theorem smv {m m' : Mem} {L L' : List Nat} {fn : Func} {b i b' i' y c : Nat} {ty : MemTy}
    (h : Slot m (F fn L b i) y c ty) (hL : L'[y]? = L[y]?) (e : m'.blocks c = m.blocks c) : Slot m' (F fn L' b' i') y c ty :=
  ⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩

theorem smvO {N : Nat} {m m' : Mem} {L L' : List Nat} {fn : Func} {b i b' i' y c : Nat} {ty : MemTy} {own : Nat → Prop}
    (h : Slot m (F fn L b i) y c ty) (hL : L'[y]? = L[y]?) (k : KeepsOut N m m' [] own) (lt : c < N) (no : ¬own c) :
    Slot m' (F fn L' b' i') y c ty :=
  ⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, k.owned c lt no h.own,
    (k.root c _ lt no h.own.root).2.1.trans h.size⟩

/-- A `KeepsOut` of no object whose owned blocks are all from `M` on keeps every object below `M`. -/
theorem kclean {N M : Nat} {m m' : Mem} {own : Nat → Prop} (k : KeepsOut N m m' [] own)
    (no : ∀ b, b < M → ¬own b) (le : M ≤ N) : KeepsAll M m m' := fun _ _ =>
  ⟨fun b off t ty lt _ => k.read b off t ty (by omega) (no b lt) (by simp),
   fun b off t lt _ c => k.can b off t (by omega) (no b lt) (by simp) c, fun b k' lt r => k.root b k' (by omega) (no b lt) r,
   fun b lt o => k.owned b (by omega) (no b lt) o, fun b lt d => k.dead b (by omega) d, fun b lt => k.kind b (by omega)⟩

/-- `live` keeps every block below the next but the local's old one. -/
theorem live_keeps (m : Mem) (b0 w : Nat) {rs : List (Value × Nat)} :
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

theorem outside_ptr {b o pb po n : Nat} (w : Nat) {t : Tag} {ty : MemTy} (hw : ty.width = w)
    (h : b ≠ pb ∨ o + w ≤ po ∨ po + n ≤ o) : Outside (.ptr pb po t) n b o ty := by
  intro _ _ _ e; cases e; rw [hw]; exact h

theorem outs_cons {b o : Nat} {ty : MemTy} {p : Value} {n : Nat} {rs : List (Value × Nat)}
    (h : Outside p n b o ty) (t : ∀ r ∈ rs, Outside r.1 r.2 b o ty) : ∀ r ∈ (p, n) :: rs, Outside r.1 r.2 b o ty := by
  intro r hr
  rcases List.mem_cons.1 hr with rfl | hr
  · exact h
  · exact t r hr

theorem outs_nil {b o : Nat} {ty : MemTy} : ∀ r ∈ ([] : List (Value × Nat)), Outside r.1 r.2 b o ty := by
  intro r hr; cases hr

theorem inside_ptr {pb po qb qo n : Nat} (w : Nat) {t t' : Tag} {ty : MemTy} (hw : ty.width = w) (e : pb = qb)
    (h1 : po ≤ qo) (h2 : qo + w ≤ po + n) : ∀ a b c d e' f, Value.ptr pb po t = .ptr a b c → Value.ptr qb qo t' = .ptr d e' f →
      a = d ∧ b ≤ e' ∧ e' + ty.width ≤ b + n := by
  intro _ _ _ _ _ _ x y; cases x; cases y; rw [hw]; exact ⟨e, h1, h2⟩

theorem within_ptr {b qo po n n' : Nat} {t t' : Tag} (h1 : po ≤ qo) (h2 : qo + n ≤ po + n') :
    Within (.ptr b qo t) n (.ptr b po t') n' := by
  intro _ _ _ e; cases e; exact ⟨po, t', rfl, h1, h2⟩

section Steps

variable {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {L : List Nat} {b i x b0 : Nat}
  {rs : List (Value × Nat)} {own : Nat → Prop}

/-- `live x` of a scalar local. -/
theorem live_val {ty : MemTy} (I : Inv rs own m0 m L) (hs : (F fn L b i).stmt? = some (.live x))
    (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.val ty)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      Slot m' (F fn (L.set x m.next) b (i + 1)) x m.next ty ∧ Inv rs own m0 m' (L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) ∧
      ∀ rs' : List (Value × Nat), KeepsOut m.next m m' rs' (· = b0) :=
  ⟨_, step_stmt hs (by simp) (exec_live h0 ht), live_slot (fr := F fn L b i) h0 ht, I.live h0 _, by simp,
    live_eq m b0 _, fun _ => live_keeps m b0 _⟩

/-- `live x` of an object local: a fresh block of its size, reached only through its root. -/
theorem live_obj {n : Nat} (I : Inv rs own m0 m L) (hs : (F fn L b i).stmt? = some (.live x))
    (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.obj n)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      m'.Own m.next ∧ (m'.blocks m.next).size = n ∧ Inv rs own m0 m' (L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) :=
  ⟨_, step_stmt hs (by simp) (exec_live h0 ht), Mem.own_alloc_fresh _ _ _, size_fresh _ _ _, I.live h0 _, by simp,
    live_eq m b0 _⟩

/-- `live x` then `x = rv`, of a scalar local, `rv` changing nothing. -/
theorem live_assign {ty : MemTy} {rv : Rvalue} {v : Value} (I : Inv rs own m0 m L)
    (hs1 : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.val ty))
    (hs2 : (F fn L b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m1 : Mem, (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      m1.rvalue (F fn (L.set x m.next) b (i + 1)) rv = .ok (m1, v))
    (adm : ty.admits v = true) :
    ∃ m', Reach P o (St m k (F fn L b i)) (St m' k (F fn (L.set x m.next) b (i + 2))) ∧
      Val m' (F fn (L.set x m.next) b (i + 2)) x m.next ty v ∧ Inv rs own m0 m' (L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) := by
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := sl1.store adm
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? h0)
  have hn := I.next
  refine ⟨m2, (Reach.one st1).step (step_stmt hs2 (by simp) (exec_assign (hr m1 e1) hw)), v2.next,
    I1.local_ (fun c lt => o2 c (by omega)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm), by rw [n2, n1],
    fun c n1' n2' => by rw [o2 c (by omega), e1 c n1' n2']⟩

/-- A step through `dead x` of an object local `x` from `m0.next` on. -/
theorem step_dead (I : Inv rs own m0 m L) (hs : (F fn L b i).stmt? = some (.dead x)) (h0 : L[x]? = some b0) :
    P.step o (St m k (F fn L b i)) = St (m.endBlock b0) k (F fn L b (i + 1)) ∧ Inv rs own m0 (m.endBlock b0) L := by
  refine ⟨step_stmt hs (by simp) (by simp only [Mem.exec, h0]; rfl), ?_⟩
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? h0)
  exact I.call' (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega))
    (fun c _ d => by by_cases e : c = b0 <;> simp [Mem.endBlock, e, d])
    (fun c le => by have := I.fresh c le; by_cases e : c = b0 <;> simp [Mem.endBlock, e, this]) (I.fresh.endBlock _)
    (Nat.le_refl _)

/-- `live x` then `x = g(args)`, `g` returning `U` and only loading. -/
theorem live_call {ty : MemTy} {g : String} {callee : Func} {args : List Operand} {vs : List Value} {U : Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I : Inv rs own m0 m L) (hs1 : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0)
    (ht : fn.locals[x]? = some (.val ty))
    (hs2 : (F fn L b (i + 1)).stmt? = some (.call (some (.var x)) g args))
    (ev : ∀ m1 : Mem, (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      m1.operands (F fn (L.set x m.next) b (i + 1)) args = .ok (m1, vs))
    (found : P.find g = some callee) (spec : Triple P callee pre post)
    (hpre : ∀ m1 : Mem, Inv rs own m0 m1 (L.set x m.next) → (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      pre m1 vs)
    (hpost : ∀ m1 r m', post m1 vs r m' → r = .ret (some U) ∧ Loads m1 m')
    (adm : ty.admits U = true) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn (L.set x m.next) b (i + 2))) ∧
      Val m' (F fn (L.set x m.next) b (i + 2)) x m.next ty U ∧ Inv rs own m0 m' (L.set x m.next) ∧
      KeepsOut m.next m m' [] (· = b0) ∧ m.next < m'.next := by
  obtain ⟨m1, st1, sl1, I1, n1, e1, lk⟩ := live_val (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m1 k (F fn (L.set x m.next) b (i + 1))) spec rfl rfl hs2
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
theorem assign_at {ty : MemTy} {rv : Rvalue} {v : Value} {r br bo ob off : Nat}
    (hs : (F fn L b i).stmt? = some (.assign (.«at» r off ty) rv)) (hr' : Val m (F fn L b i) r br .ptr (.ptr bo ob 0))
    (ow : m.Own bo) (fits : ob + off + ty.width ≤ (m.blocks bo).size)
    (hr : m.rvalue (F fn L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ m.store (.ptr bo (ob + off) 0) ty v = .ok m' ∧
      m'.read (.ptr bo (ob + off) 0) ty = some v ∧ m'.Own bo ∧ (∀ c, c ≠ bo → m'.blocks c = m.blocks c) := by
  obtain ⟨m', hs', ow', rd, -, -, oth⟩ := store_own (off := ob + off) ow fits adm
  have hoff : m.offset (.ptr bo ob 0) off 1 = .ok (.ptr bo (ob + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  exact ⟨m', step_stmt hs (by simp) (exec_assign hr (write_at hr'.loc hr'.own hr'.read hoff hs')), hs', rd, ow', oth⟩

end Steps

theorem _root_.TbcHeap.Inv.loadsP {m0 m1 m2 : Mem} {l : List Nat} {rs : List (Value × Nat)} {own : Nat → Prop}
    (I : Inv rs own m0 m1 l) (L : Loads m1 m2) : Inv rs own m0 m2 l :=
  I.call (KeepsOut.of_loads L (Nat.le_refl _)) L.gone L.fresh L.next


/-- `==` of two pointers inside live blocks: whether they are one block and offset. -/
theorem ptrCmp_obj {m : Mem} {b o b' o' : Nat} {t t' : Tag} (al : (m.blocks b).alive = true)
    (al' : (m.blocks b').alive = true) (lt : o < (m.blocks b).size) (lt' : o' < (m.blocks b').size) :
    m.ptrCmp .eq (.ptr b o t) (.ptr b' o' t') = .ok (if b = b' ∧ o = o' then 1 else 0) := by
  simp only [Mem.ptrCmp, Mem.ptrEq, al, al', and_self, ite_true]
  by_cases e : b = b'
  · subst e; by_cases e' : o = o' <;> simp [e']
  · simp [e, lt, lt']

/-- The terminator `resume` of a landing pad handling `e`: the frame ends and `e` unwinds on. -/
theorem step_resume_term {P : Program} {o : Oracle} {m : Mem} {k : Nat} {fr : Frame} {more : List Frame} {e : String}
    (ht : fr.term? = some .resume) (he : fr.exn = some e) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m.release fr, made := k, stack := more, status := .unwind e } := by
  obtain ⟨blk, hb, hi, et⟩ := Frame.term?_block ht
  simp [Program.step, Program.instr, hb, hi, et, he]

/-- An index that a list answers is below its length. -/
theorem lt_of_get {L : List Nat} {x c : Nat} (h : L[x]? = some c) : x < L.length :=
  Nat.lt_of_not_le fun le => by rw [List.getElem?_eq_none le] at h; cases h

theorem own_lt {m : Mem} {b : Nat} (o : m.Own b) (fresh : m.Fresh) : b < m.next :=
  Nat.lt_of_not_le fun le => by have := fresh b le; rw [o.1] at this; cases this

end TbcHeap.Flow
