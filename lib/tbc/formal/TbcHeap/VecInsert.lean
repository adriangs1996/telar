import TbcHeap.VecPush
import TbcHeap.Flow

/-!
# `Vec<int>::insert(index, value)`, against `TbcDs.Vec.insert`

The triple of `insert` (`insertFn`) against the model's `insert` with the minimum capacity of 16 `int`s and
relocation by bytes, as `int` is relocatable. Its paths: past the size it traps (`TELAR_CHECK`); at the size
it is `emplace`, whose triple `VecPush.lean` proves; in full storage the value is constructed in its slot of
storage of the grown capacity, the others relocated around it by two `relocate`s, the old storage freed; with
room the later values move up one slot by `memmove` and the value is constructed in the slot left. The
result is `atMut(index)`. Growth unwinds `std::bad_alloc` or `std::bad_array_new_length` as `push` does,
with the `Vec` as it was. The last section instantiates the triple over the lowered program.
-/

namespace TbcHeap.Lowered.VecInsert

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.VecInt
open TbcHeap.Lowered.BoxInt (u64 Fits ptr_width Mem.Root.canWrite)
open TbcHeap.Lowered.OptionInt (i32_width bool_width Disjoint ConstructPre ConstructPost construct_at_correct)
open TbcHeap.Flow (Reach Reach.one Reach.trans Reach.step Reach.fin Reach.done Fin Fin.mono F St vmv live_val
  loads_all smvK vmvK)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## The model -/

/-- The capacity `insert` leaves, before the end: the old one with room, the grown one without. -/
theorem insert_cap {v v' : TbcDs.Vec Int} {l : List Int} (h : v.Rep l) {i : Nat} {y : Int} (hi : i < v.size)
    (he : v.insert 16 true i y = .ok v') :
    v'.raw.cap = if v.size < v.raw.cap then v.raw.cap else TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) := by
  have hc := h.2.1
  unfold TbcDs.Vec.insert at he
  rw [ite_eq_right (by omega), ite_eq_right (by omega)] at he
  by_cases full : v.size = v.raw.cap
  · rw [ite_eq_left full] at he
    rw [ite_eq_right (by omega)]
    let cap := TbcDs.Vec.grown 16 v.raw.cap (v.size + 1)
    have hcap : v.size + 1 ≤ cap := TbcDs.Vec.grown_ge _ _ _
    rw [TbcDs.Raw.construct_ok y (r := TbcDs.Raw.fresh cap) (i := i) (by simp [TbcDs.Raw.fresh]; omega) rfl] at he
    let s0 : TbcDs.Raw Int :=
      { (TbcDs.Raw.fresh cap : TbcDs.Raw Int) with slot := TbcCore.update (TbcDs.Raw.fresh cap : TbcDs.Raw Int).slot i (some y) }
    obtain ⟨r1, s1, he1, hc1, hcs1, hd1, hr1⟩ := TbcDs.relocate_ok i v.raw s0 0 0
      (fun k hk => ⟨by omega, by simpa using h.slot_lt (i := k) (by omega)⟩)
      (fun k hk => ⟨by simp [s0, TbcDs.Raw.fresh]; omega, by simp [s0, TbcCore.update, TbcDs.Raw.fresh]; omega⟩)
    obtain ⟨r2, s2, he2, -, hcs2, -, -⟩ := TbcDs.relocate_ok (v.size - i) r1 s1 i (i + 1)
      (fun k hk => ⟨by omega, by rw [hr1, ite_eq_right (by omega)]; exact h.slot_lt (by omega)⟩)
      (fun k hk => ⟨by rw [hcs1]; simp [s0, TbcDs.Raw.fresh]; omega, by
        rw [hd1, ite_eq_right (by omega)]; simp [s0, TbcCore.update, TbcDs.Raw.fresh]; omega⟩)
    have he1' : TbcDs.relocate v.raw { cap := cap, slot := TbcCore.update (fun _ => none) i (some y) } 0 0 i =
        .ok (r1, s1) := he1
    simp only [TbcDs.Raw.fresh] at he
    simp only [he1', he2, Res.ok_bind, Res.pure_eq, Res.ok.injEq] at he
    subst he
    simp [hcs2, hcs1, s0, TbcDs.Raw.fresh, cap]
  · rw [ite_eq_right full, ite_eq_left rfl] at he
    rw [ite_eq_left (by omega)]
    obtain ⟨r1, he1, hc1, hs1⟩ := TbcDs.shiftUp_ok i (v.size - i) v.raw (by omega)
      (fun k hk => h.slot_lt (by omega)) (h.slot_ge (by omega))
    have hfree : r1.slot i = none := by rw [hs1, ite_eq_left rfl]
    simp only [he1, Res.ok_bind] at he
    rw [TbcDs.Raw.construct_ok y (by omega) hfree] at he
    simp only [Res.ok_bind, Res.pure_eq, Res.ok.injEq] at he
    subst he
    exact hc1

/-- At the end, `insert` is `push`. -/
theorem insert_end (v : TbcDs.Vec Int) (y : Int) : v.insert 16 true v.size y = v.push 16 y := by
  unfold TbcDs.Vec.insert
  rw [ite_eq_right (by omega), ite_eq_left rfl]

/-! ## The triple's terms -/

/-- What `insert(index, value)` needs: a fresh memory, `this` designating a `Vec`, an index, a
`std::size_t`, and an `int`. -/
def InsertPre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) (y : Int) (m : Mem) (vs : List Value) :
    Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int i, .int y] ∧ VecAt m pb off v l ∧ i < 2 ^ 64 ∧ i32.admits (.int y) = true

/-- On a return, the `Vec` is modeled by what `Vec.insert` gives, holding the list with `y` inserted at
`i`, its allocator as it was, and the result points to slot `i` of its storage, which reads `y`; with room
its storage is the old one and nothing from `m.next` on is alive, without room it is new storage, the only
block alive from `m.next` on, with the old one freed; nothing else below the call changed but the `Vec`'s
32 bytes. Past the size it traps, as the model does, with the `Vec` as it was. Only without room does it
unwind, with the `Vec` as it was and nothing allocated: `std::bad_alloc` on `malloc`'s null when the grown
capacity's bytes fit `PTRDIFF_MAX`, `std::bad_array_new_length` when they pass it. -/
def InsertPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) (y : Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some r), m' => ∃ v' hb, v.insert 16 true i y = .ok v' ∧ VecAt m' pb off v' (l.insertIdx i y) ∧
      Owns m' pb off hb ∧
      ((v.size < v.raw.cap ∧ Owns m pb off hb ∧ m'.DeadFrom m.next) ∨ (v.raw.cap ≤ v.size ∧ m.next ≤ hb)) ∧
      r = .ptr hb (4 * i) 0 ∧ m'.read r i32 = some (.int y) ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧
      (∀ hb', Owns m pb off hb' → hb' ≠ hb → (m'.blocks hb').alive = false) ∧ m'.Fresh ∧
      (∀ b, m.next ≤ b → (m'.blocks b).alive = true → b = hb) ∧ m.next ≤ m'.next
  | .trap, m' => v.insert 16 true i y = .trap ∧ VecAt m' pb off v l ∧ KeepsAll m.next m m'
  | .unwind e, m' => i ≤ v.size ∧ v.raw.cap ≤ v.size ∧
      ((e = "std::bad_alloc" ∧ TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount) ∨
        (e = "std::bad_array_new_length" ∧ maxCount < TbcDs.Vec.grown 16 v.raw.cap (v.size + 1))) ∧
      VecAt m' pb off v l ∧ KeepsAll m.next m m' ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- A slot of a `Vec`'s storage holding a value reads it. -/
theorem VecAt.read_at {m : Mem} {pb off hb : Nat} {v : TbcDs.Vec Int} {l : List Int} (h : VecAt m pb off v l)
    (ow : Owns m pb off hb) {j : Nat} {x : Int} (hx : l[j]? = some x) : m.read (.ptr hb (4 * j) 0) i32 = some (.int x) := by
  obtain ⟨it, ri, hi⟩ := h.items
  unfold Owns at ow
  rw [ow] at ri
  cases ri
  have jl : j < l.length := by
    rcases Nat.lt_or_ge j l.length with lt | ge
    · exact lt
    · rw [List.getElem?_eq_none ge] at hx; cases hx
  have := h.rep.1
  have := h.rep.2.1
  rcases hi with ⟨e, -⟩ | ⟨hb', e, -, ha⟩
  · cases e
  · cases e
    exact (ha.slot j x (by omega) (by rw [h.rep.2.2 j]; exact hx)).1

/-! ## Steps -/

/-- What loads leave of a memory: every block below it as it was up to permissions, the blocks reached
only through their roots as they were. -/
structure LD (m m' : Mem) : Prop where
  keeps : KeepsAll m.next m m'
  next : m'.next = m.next
  fresh : m.Fresh → m'.Fresh
  alive : ∀ b, (m'.blocks b).alive = (m.blocks b).alive
  own : ∀ b, m.Own b → m'.blocks b = m.blocks b

theorem LD.refl (m : Mem) : LD m m :=
  ⟨KeepsAll.of_blocks fun _ _ => rfl, rfl, id, fun _ => rfl, fun _ _ => rfl⟩

theorem LD.trans {m m' m'' : Mem} (h : LD m m') (h' : LD m' m'') : LD m m'' :=
  ⟨h.keeps.trans (by rw [← h.next]; exact h'.keeps), by rw [h'.next, h.next], fun f => h'.fresh (h.fresh f),
   fun b => by rw [h'.alive, h.alive],
   fun b o => by rw [h'.own b (Mem.Own.of_block_eq (h.own b o) o), h.own b o]⟩

theorem LD.of_load {m m' : Mem} {q : Value} {ty : MemTy} {w : Value} (hl : m.load q ty = .ok (m', w)) : LD m m' := by
  have nx : m'.next = m.next := by
    unfold Mem.load at hl
    obtain ⟨_, -, hl⟩ := bind_ok hl
    obtain ⟨_, -, hl⟩ := bind_ok hl
    obtain ⟨_, -, hl⟩ := bind_ok hl
    cases (Prod.mk.inj (pure_ok hl)).1
    rfl
  exact ⟨fun _ _ => Keeps.of_load hl, nx, fun f => f.load hl, alive_load hl, fun b o => o.load_eq hl⟩

theorem inv_ld {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m m' : Mem} {L : List Nat}
    (I : Inv rs own m0 m L) (d : LD m m') : Inv rs own m0 m' L :=
  ⟨d.fresh I.fresh, I.conf.of_alive d.alive, I.keeps.trans (KeepsOut.of_all (d.keeps.mono I.next)),
   by have := I.next; have := d.next; omega, I.above, fun b hb => by have := I.below b hb; have := d.next; omega⟩

/-- Block `c` of `m'` reads as in `m`, reached only through its root, of the same size and kind. -/
structure Sm (m m' : Mem) (c : Nat) : Prop where
  own : m'.Own c
  size : (m'.blocks c).size = (m.blocks c).size
  kind : (m'.blocks c).kind = (m.blocks c).kind
  read : ∀ off t ty, m'.read (.ptr c off t) ty = m.read (.ptr c off t) ty

theorem Sm.of_eq {m m' : Mem} {c : Nat} (o : m.Own c) (e : m'.blocks c = m.blocks c) : Sm m m' c :=
  ⟨Mem.Own.of_block_eq e o, by rw [e], by rw [e], fun off t ty => read_of_block_eq e off t ty⟩

theorem Sm.trans {m m' m'' : Mem} {c : Nat} (h : Sm m m' c) (h' : Sm m' m'' c) : Sm m m'' c :=
  ⟨h'.own, h'.size.trans h.size, h'.kind.trans h.kind, fun off t ty => (h'.read off t ty).trans (h.read off t ty)⟩

theorem Sm.of_keeps {N : Nat} {m m' : Mem} {c : Nat} {p : Value} {n : Nat} (k : Keeps N m m' p n) (lt : c < N)
    (o : m.Own c) (ap : Apart p c) : Sm m m' c :=
  ⟨k.own c lt o, (k.root c _ lt o.root).2.1, k.kind c lt,
   fun off t ty => k.read c off t ty lt fun pb _ _ e => Or.inl (ap pb _ _ e)⟩

theorem Sm.of_all {N : Nat} {m m' : Mem} {c : Nat} (k : KeepsAll N m m') (lt : c < N) (o : m.Own c) : Sm m m' c :=
  Sm.of_keeps (k .null 0) lt o fun _ _ _ e => by cases e

theorem Sm.of_keepsOut {N : Nat} {m m' : Mem} {c : Nat} {own : Nat → Prop} (k : KeepsOut N m m' [] own) (lt : c < N)
    (no : ¬own c) (o : m.Own c) : Sm m m' c :=
  ⟨k.owned c lt no o, (k.root c _ lt no o.root).2.1, k.kind c lt, fun off t ty => k.read c off t ty lt no (by simp)⟩

theorem Val.sm {m m' : Mem} {fn : Func} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    (h : Val m (F fn L b i) y c ty v) (hL : L'[y]? = L[y]?) (s : Sm m m' c) : Val m' (F fn L' b' i') y c ty v :=
  ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, s.own, s.size.trans h.size⟩,
    by rw [s.read]; exact h.read⟩

theorem Slot.sm {m m' : Mem} {fn : Func} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy}
    (h : Slot m (F fn L b i) y c ty) (hL : L'[y]? = L[y]?) (s : Sm m m' c) : Slot m' (F fn L' b' i') y c ty :=
  ⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, s.own, s.size.trans h.size⟩

theorem HeapArr.sm {m m' : Mem} {hb : Nat} {r : TbcDs.Raw Int} (h : HeapArr m hb r) (s : Sm m m' hb) : HeapArr m' hb r :=
  ⟨s.own, s.kind ▸ h.heap, s.size.trans h.size, fun i x lt hx => by rw [s.read]; exact h.slot i x lt hx⟩

/-- A field of the object a pointer local points to, in a block its root may read. -/
theorem opF {m : Mem} {fr : Frame} {x c pb off n k : Nat} {ty : MemTy} {w : Value}
    (h0 : Val m fr x c .ptr (.ptr pb off 0)) (root : m.Root pb n) (hr : m.read (.ptr pb (off + k) 0) ty = some w) :
    ∃ m', m.operand fr (.copy (.«at» x k ty)) = .ok (m', w) ∧ LD m m' := by
  obtain ⟨m', op, hl, -, -, -, -⟩ := operand_field h0.loc h0.own h0.read (root.canRead off) hr
  exact ⟨m', op, LD.of_load hl⟩

section Steps

variable {P : Program} {o : Oracle} {k : Nat} {fn : Func} {rs : List (Value × Nat)} {own : Nat → Prop}
  {m0 m : Mem} {L Li : List Nat} {b i x : Nat}

/-- `x := rv` into a live scalar local, `rv` only loading. -/
theorem set_step {m1 : Mem} {c : Nat} {ty : MemTy} {rv : Rvalue} {v : Value}
    (I : Inv rs own m0 m Li) (S : Slot m (F fn L b i) x c ty) (hc : m0.next ≤ c)
    (hs : (F fn L b i).stmt? = some (.assign (.var x) rv)) (hr : m.rvalue (F fn L b i) rv = .ok (m1, v)) (d : LD m m1)
    (adm : ty.admits v = true) :
    ∃ m2, P.step o (St m k (F fn L b i)) = St m2 k (F fn L b (i + 1)) ∧ Val m2 (F fn L b (i + 1)) x c ty v ∧
      Inv rs own m0 m2 Li ∧ m2.next = m.next ∧ ∀ c', c' ≠ c → m.Own c' → Sm m m2 c' := by
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := (S.of_block_eq (d.own c S.own)).store adm
  have I1 := inv_ld I d
  have dn := d.next
  refine ⟨m2, step_stmt hs (by simp) (exec_assign hr hw), v2.next,
    I1.local_ (fun b lt => o2 b (by omega)) (f2 I1.fresh) a2 (by omega), by omega,
    fun c' ne ow => Sm.of_eq ow ((o2 c' ne).trans (d.own c' ow))⟩

/-- `live x` then `x := rv`, `rv` only loading. -/
theorem ls {b0 : Nat} {ty : MemTy} {rv : Rvalue} {v : Value}
    (I : Inv rs own m0 m L) (hs1 : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0)
    (ht : fn.locals[x]? = some (.val ty)) (hs2 : (F fn L b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m1 : Mem, Inv rs own m0 m1 (L.set x m.next) → (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      ∃ m2, m1.rvalue (F fn (L.set x m.next) b (i + 1)) rv = .ok (m2, v) ∧ LD m1 m2)
    (adm : ty.admits v = true) :
    ∃ m', Reach P o (St m k (F fn L b i)) (St m' k (F fn (L.set x m.next) b (i + 2))) ∧
      Val m' (F fn (L.set x m.next) b (i + 2)) x m.next ty v ∧ Inv rs own m0 m' (L.set x m.next) ∧
      m'.next = m.next + 1 ∧ ∀ c, c ≠ b0 → c < m.next → m.Own c → Sm m m' c := by
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨m2, rv2, d⟩ := hr m1 I1 e1
  obtain ⟨m3, st2, v3, I3, n3, e3⟩ := set_step (P := P) (o := o) (k := k) I1 sl1 (by have := I.next; omega) hs2 rv2 d adm
  refine ⟨m3, (Reach.one st1).step st2, v3, I3, by omega, fun c n1' lt ow => ?_⟩
  have s1 := Sm.of_eq ow (e1 c n1' (by omega))
  exact s1.trans (e3 c (by omega) s1.own)

/-- `live x` in a frame that also keeps alive a block `hN` it allocated. -/
theorem live_val' {hN b0 : Nat} {ty : MemTy} (I : Inv rs own m0 m (hN :: L))
    (hs : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.val ty)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      Slot m' (F fn (L.set x m.next) b (i + 1)) x m.next ty ∧ Inv rs own m0 m' (hN :: L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) :=
  ⟨_, step_stmt hs (by simp) (exec_live h0 ht), live_slot (fr := F fn L b i) h0 ht,
    I.live (x := x + 1) (by simpa using h0) _, by simp, Flow.live_eq m b0 _⟩

/-- `ls`, in a frame that also keeps alive a block `hN` it allocated. -/
theorem ls' {hN b0 : Nat} {ty : MemTy} {rv : Rvalue} {v : Value}
    (I : Inv rs own m0 m (hN :: L)) (hs1 : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0)
    (ht : fn.locals[x]? = some (.val ty)) (hs2 : (F fn L b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m1 : Mem, Inv rs own m0 m1 (hN :: L.set x m.next) → (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      ∃ m2, m1.rvalue (F fn (L.set x m.next) b (i + 1)) rv = .ok (m2, v) ∧ LD m1 m2)
    (adm : ty.admits v = true) :
    ∃ m', Reach P o (St m k (F fn L b i)) (St m' k (F fn (L.set x m.next) b (i + 2))) ∧
      Val m' (F fn (L.set x m.next) b (i + 2)) x m.next ty v ∧ Inv rs own m0 m' (hN :: L.set x m.next) ∧
      m'.next = m.next + 1 ∧ ∀ c, c ≠ b0 → c < m.next → m.Own c → Sm m m' c := by
  obtain ⟨m1, st1, sl1, I1, n1, e1⟩ := live_val' (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨m2, rv2, d⟩ := hr m1 I1 e1
  obtain ⟨m3, st2, v3, I3, n3, e3⟩ := set_step (P := P) (o := o) (k := k) I1 sl1 (by have := I.next; omega) hs2 rv2 d adm
  refine ⟨m3, (Reach.one st1).step st2, v3, I3, by omega, fun c n1' lt ow => ?_⟩
  have s1 := Sm.of_eq ow (e1 c n1' (by omega))
  exact s1.trans (e3 c (by omega) s1.own)

/-- A call of a function whose triple returns `U` and only loads, its value into a live scalar local. -/
theorem call_set {c : Nat} {ty : MemTy} {g : String} {fc : Func} {args : List Operand} {vs : List Value} {U : Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I : Inv rs own m0 m Li) (S : Slot m (F fn L b i) x c ty) (hc : m0.next ≤ c) (hcl : c < m.next)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some fc) (spec : Triple P fc pre post) (hp : pre m vs)
    (hpost : ∀ r m', post m vs r m' → r = .ret (some U) ∧ Loads m m') (adm : ty.admits U = true) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ Val m' (F fn L b (i + 1)) x c ty U ∧
      Inv rs own m0 m' Li ∧ m.next ≤ m'.next ∧ (∀ c', c' ≠ c → c' < m.next → m.Own c' → Sm m m' c') ∧
      ∃ m1, post m vs (.ret (some U)) m1 ∧ Loads m m1 ∧ ∀ c', c' ≠ c → m'.blocks c' = m1.blocks c' := by
  obtain ⟨n, r, m1, hq, ha⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨rfl, ld⟩ := hpost r m1 hq
  obtain ⟨k1, e⟩ := ha.ret_ex
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := (smvK (b' := b) (i' := i) S (loads_all ld) hcl).store adm
  have I1 : Inv rs own m0 m1 Li := I.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
  have := ld.next
  refine ⟨m2, k1, (show Reach P o _ _ from ⟨n, e⟩).step (step_resume_some hs hw), v2.next,
    I1.local_ (fun b lt => o2 b (by omega)) (f2 I1.fresh) a2 (by omega), by omega, fun c' ne lt ow => ?_,
    m1, hq, ld, o2⟩
  exact (Sm.of_all (loads_all ld) lt ow).trans (Sm.of_eq (ld.own c' lt ow) (o2 c' ne))

end Steps

/-- A step that changed block `hb`, below the frame, and kept every other block, every block's liveness
and kind, and the next block. -/
theorem inv_touch {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m m' : Mem} {L : List Nat} {hb : Nat}
    (I : Inv rs own m0 m L) (ow : own hb) (oth : ∀ b, b ≠ hb → m'.blocks b = m.blocks b)
    (same : ∀ b, (m'.blocks b).alive = (m.blocks b).alive ∧ (m'.blocks b).kind = (m.blocks b).kind)
    (nx : m'.next = m.next) : Inv rs own m0 m' L :=
  ⟨fun b le => by rw [(same b).1]; exact I.fresh b (by omega), I.conf.of_alive fun b => (same b).1,
   I.keeps.trans (KeepsOut.of_blocks (fun b _ ne => oth b fun e => ne (e ▸ ow)) (fun b _ => (same b).2)
     (fun b _ d => by rw [(same b).1]; exact d)),
   by rw [nx]; exact I.next, I.above, fun b hb' => by rw [nx]; exact I.below b hb'⟩

/-! ## The paths past the end check -/

/-- The finds `insert` needs, by name. -/
structure Finds (P : Program) : Prop where
  malloc : P.find "malloc" = none
  free : P.find "free" = none
  memcpy : P.find "memcpy" = none
  memmove : P.find "memmove" = none
  a2 : P.find allocateFn_2.name = some allocateFn_2
  a : P.find allocateFn.name = some allocateFn
  r : P.find rawFn.name = some rawFn
  l : P.find relocateFn.name = some relocateFn
  f2 : P.find deallocateFn_2.name = some deallocateFn_2
  d : P.find deallocateFn.name = some deallocateFn
  c : P.find construct_atFn.name = some construct_atFn
  g : P.find grownCapacityFn.name = some grownCapacityFn
  b : P.find backMutFn.name = some backMutFn
  e : P.find emplaceFn_2.name = some emplaceFn_2
  m : P.find atMutFn.name = some atMutFn

set_option maxHeartbeats 1600000 in
/-- With room: the later values move up one slot by `memmove`, and the value is constructed in the slot
left. -/
theorem room_path {P : Program} (fd : Finds P)
    {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} {i : Nat} {y : Int} {M m : Mem} {L : List Nat} {o : Oracle}
    {k : Nat} {vs0 : List Value}
    (fresh : M.Fresh) (h : VecAt M pb off v l) (ay : i32.admits (.int y) = true) (il : i < v.size)
    (room : v.size < v.raw.cap)
    (I : Inv [] (fun _ => False) M m L) (hm : M.next + 26 ≤ m.next)
    (v0 : Val m (F insertFn L 6 0) 0 (M.next + 0) .ptr (.ptr pb off 0))
    (v1 : Val m (F insertFn L 6 0) 1 (M.next + 1) u64 (.int i))
    (v2 : Val m (F insertFn L 6 0) 2 (M.next + 2) i32 (.int y))
    (lx : ∀ x, 7 ≤ x → x < 26 → L[x]? = some (M.next + x)) :
    Fin P o (St m k (F insertFn L 6 0)) (fun r m' => InsertPost pb off v l i y M vs0 r m') := by
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨q0, rq0, adq0⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  obtain ⟨hb, rfl, hne, ha⟩ : ∃ hb, it = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr M hb v.raw := by
    rcases hi with ⟨-, c0⟩ | hi
    · omega
    · exact hi
  have hlt := ha.lt fresh
  have hm0 := I.next
  have ilt : i < 2 ^ 64 := by omega
  have rdI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) M m' L' → ∀ b o ty, b < M.next →
      m'.read (.ptr b o 0) ty = M.read (.ptr b o 0) ty := fun I' b o ty lt => I'.keeps.read b o 0 ty lt id (by simp)
  have rootI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) M m' L' → m'.Root pb n :=
    fun I' => I'.keeps.root pb n plt id root
  have haI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) M m' L' → HeapArr m' hb v.raw :=
    fun I' => ha.of_keepsOut I'.keeps hlt id (by simp)
  obtain ⟨v', hins, rep'⟩ := (TbcDs.Vec.insert_rep h.rep 16 true i y).1 (by rw [← h.rep.1]; omega)
  have cap' := insert_cap h.rep il hins
  rw [ite_eq_left room] at cap'
  have sz' : v'.size = v.size + 1 := by
    rw [rep'.1, List.length_insertIdx, ite_eq_left (by rw [← h.rep.1]; omega), h.rep.1]
  -- `live 19`, `items_ + index` into it.
  obtain ⟨m1, R1, x19, I1, n1, s1⟩ := ls (P := P) (o := o) (k := k) (b := 6) (i := 0) (x := 19) (ty := .ptr)
    (v := .ptr hb (0 + i * 4) 0) I rfl (lx 19 (by decide) (by decide)) rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L.set 19 m.next) (b' := 6) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L.set 19 m.next) (b' := 6) (i' := 1) v1 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I') (by rw [rdI I' _ _ _ plt]; exact ri)
      have haA := haI (inv_ld I' d)
      exact ⟨ma, rvalue_offset' op (v1'.of_block_eq (d.own _ v1'.own)).int
        (offset_scaled i 4 haA.own.1 (by rw [haA.size]; omega)), d⟩) rfl
  generalize hL1 : L.set 19 m.next = L1 at R1 x19 I1
  have g1 : ∀ y, y ≠ 19 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := Val.sm (L' := L1) (b' := 6) (i' := 2) v0 (g1 0 (by decide)) (s1 _ (by omega) (by omega) v0.own)
  have v11 := Val.sm (L' := L1) (b' := 6) (i' := 2) v1 (g1 1 (by decide)) (s1 _ (by omega) (by omega) v1.own)
  have v21 := Val.sm (L' := L1) (b' := 6) (i' := 2) v2 (g1 2 (by decide)) (s1 _ (by omega) (by omega) v2.own)
  -- `live 20`, `items_ + index + 1` into it.
  obtain ⟨m2, R2, x20, I2, n2, s2⟩ := ls (P := P) (o := o) (k := k) (b := 6) (i := 2) (x := 20) (ty := .ptr)
    (v := .ptr hb (0 + i * 4 + 1 * 4) 0) I1 rfl (by rw [g1 20 (by decide)]; exact lx 20 (by decide) (by decide)) rfl rfl
    (fun m' I' e' => by
      have x19' := vmv (L' := L1.set 20 m1.next) (b' := 6) (i' := 3) x19 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have haA := haI I'
      exact ⟨m', rvalue_offset' x19'.operand (int_const 1) (offset_scaled 1 4 haA.own.1 (by rw [haA.size]; omega)),
        LD.refl _⟩) rfl
  generalize hL2 : L1.set 20 m1.next = L2 at R2 x20 I2
  have g2 : ∀ y, y ≠ 20 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v02 := Val.sm (L' := L2) (b' := 6) (i' := 4) v01 (g2 0 (by decide)) (s2 _ (by omega) (by omega) v01.own)
  have v12 := Val.sm (L' := L2) (b' := 6) (i' := 4) v11 (g2 1 (by decide)) (s2 _ (by omega) (by omega) v11.own)
  have v22 := Val.sm (L' := L2) (b' := 6) (i' := 4) v21 (g2 2 (by decide)) (s2 _ (by omega) (by omega) v21.own)
  -- `live 21`, `items_ + index` into it.
  obtain ⟨m3, R3, x21, I3, n3, s3⟩ := ls (P := P) (o := o) (k := k) (b := 6) (i := 4) (x := 21) (ty := .ptr)
    (v := .ptr hb (0 + i * 4) 0) I2 rfl (by rw [g2 21 (by decide), g1 21 (by decide)]; exact lx 21 (by decide) (by decide))
    rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L2.set 21 m2.next) (b' := 6) (i' := 5) v02 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L2.set 21 m2.next) (b' := 6) (i' := 5) v12 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I') (by rw [rdI I' _ _ _ plt]; exact ri)
      have haA := haI (inv_ld I' d)
      exact ⟨ma, rvalue_offset' op (v1'.of_block_eq (d.own _ v1'.own)).int
        (offset_scaled i 4 haA.own.1 (by rw [haA.size]; omega)), d⟩) rfl
  generalize hL3 : L2.set 21 m2.next = L3 at R3 x21 I3
  have g3 : ∀ y, y ≠ 21 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v03 := Val.sm (L' := L3) (b' := 6) (i' := 6) v02 (g3 0 (by decide)) (s3 _ (by omega) (by omega) v02.own)
  have v13 := Val.sm (L' := L3) (b' := 6) (i' := 6) v12 (g3 1 (by decide)) (s3 _ (by omega) (by omega) v12.own)
  have v23 := Val.sm (L' := L3) (b' := 6) (i' := 6) v22 (g3 2 (by decide)) (s3 _ (by omega) (by omega) v22.own)
  have x203 := Val.sm (L' := L3) (b' := 6) (i' := 6) x20 (g3 20 (by decide)) (s3 _ (by omega) (by omega) x20.own)
  -- `live 22`, `size_ - index` into it.
  obtain ⟨m4, R4, x22, I4, n4, s4⟩ := ls (P := P) (o := o) (k := k) (b := 6) (i := 6) (x := 22) (ty := u64)
    (v := .int ((v.size - i : Nat) : Int)) I3 rfl
    (by rw [g3 22 (by decide), g2 22 (by decide), g1 22 (by decide)]; exact lx 22 (by decide) (by decide)) rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L3.set 22 m3.next) (b' := 6) (i' := 7) v03 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L3.set 22 m3.next) (b' := 6) (i' := 7) v13 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I') (by rw [rdI I' _ _ _ plt]; exact h.size)
      exact ⟨ma, rvalue_binop' (int_of_operand op) (v1'.of_block_eq (d.own _ v1'.own)).int
        (sub_eval (by omega) (by omega)), d⟩) (Flow.holds64 (by omega))
  generalize hL4 : L3.set 22 m3.next = L4 at R4 x22 I4
  have g4 : ∀ y, y ≠ 22 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 23`, `(size_ - index) * 4` into it.
  obtain ⟨m5, R5, x23, I5, n5, s5⟩ := ls (P := P) (o := o) (k := k) (b := 6) (i := 8) (x := 23) (ty := u64)
    (v := .int (((v.size - i) * 4 : Nat) : Int)) I4 rfl
    (by rw [g4 23 (by decide), g3 23 (by decide), g2 23 (by decide), g1 23 (by decide)]; exact lx 23 (by decide) (by decide))
    rfl rfl
    (fun m' I' e' => by
      have x22' := vmv (L' := L4.set 23 m4.next) (b' := 6) (i' := 9) x22 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      exact ⟨m', rvalue_binop' x22'.int (int_const 4)
        (mul_eval (a := v.size - i) (b := 4) (by omega) (by omega) (by omega)), LD.refl _⟩)
    (Flow.holds64 (by omega))
  generalize hL5 : L4.set 23 m4.next = L5 at R5 x23 I5
  have g5 : ∀ y, y ≠ 23 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have t5 : ∀ {y c ty w}, Val m3 (F insertFn L3 6 6) y c ty w → y ≠ 22 → y ≠ 23 → c < m3.next →
      c ≠ M.next + 22 → c ≠ M.next + 23 → Val m5 (F insertFn L5 6 10) y c ty w := fun hv h22 h23 lt n22 n23 =>
    Val.sm (Val.sm (L' := L4) (b' := 6) (i' := 8) hv (g4 _ h22) (s4 _ n22 lt hv.own)) (g5 _ h23)
      (s5 _ n23 (by omega) (s4 _ n22 lt hv.own).own)
  have v05 := t5 v03 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v25 := t5 v23 (by decide) (by decide) (by omega) (by omega) (by omega)
  have x205 := t5 x203 (by decide) (by decide) (by omega) (by omega) (by omega)
  have x215 := t5 x21 (by decide) (by decide) (by omega) (by omega) (by omega)
  have R5' : Reach P o (St m k (F insertFn L 6 0)) (St m5 k (F insertFn L5 6 10)) :=
    (((R1.trans R2).trans R3).trans R4).trans R5
  -- `memmove(items_ + index + 1, items_ + index, (size_ - index) * 4)`.
  have ha5 := haI I5
  have ev5 : m5.operands (F insertFn L5 6 10) [.copy (.var 20), .copy (.var 21), .copy (.var 23)] =
      .ok (m5, [.ptr hb (0 + i * 4 + 1 * 4) 0, .ptr hb (0 + i * 4) 0, .int (((v.size - i) * 4 : Nat) : Int)]) := by
    simp only [Mem.operands, x205.operand, x215.operand, x23.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨m6, hrun, cp, outR, -, oth, same, -, -, -, owns, nx6⟩ := memmove_ok (o := o) (k := k) (m := m5)
    (bd := hb) (od := 0 + i * 4 + 1 * 4) (bs := hb) (os := 0 + i * 4) (n := (v.size - i) * 4)
    (Mem.Root.canWrite ha5.own.root _) (ha5.own.root.canRead _) (fun _ => rfl) (by rw [ha5.size]; omega)
    (by rw [ha5.size]; omega)
  have st6 : P.step o (St m5 k (F insertFn L5 6 10)) =
      { mem := m6, made := k, stack := [F insertFn L5 6 10], status := .ret (some (.ptr hb (0 + i * 4 + 1 * 4) 0)) } :=
    step_extern rfl fd.memmove rfl ev5 hrun
  have st7 : P.step o { mem := m6, made := k, stack := [F insertFn L5 6 10], status := .ret (some (.ptr hb (0 + i * 4 + 1 * 4) 0)) } =
      St m6 k (F insertFn L5 6 11) := step_resume rfl
  have I6 : Inv [] (· = hb) M m6 L5 :=
    inv_touch (I5.weaken (by simp) (by simp)) rfl (fun b ne => oth b ne ne) (fun b => ⟨(same b).1, (same b).2.2⟩) nx6
  have own6 : m6.Own hb := owns hb ha5.own
  have size6 : (m6.blocks hb).size = 4 * v.raw.cap := (same hb).2.1.trans ha5.size
  have kind6 : (m6.blocks hb).kind = .heap := (same hb).2.2.trans ha5.heap
  have mv6 : ∀ {y c ty w}, Val m5 (F insertFn L5 6 10) y c ty w → c ≠ hb → Val m6 (F insertFn L5 6 11) y c ty w :=
    fun hv ne => vmv hv rfl (oth _ ne ne)
  -- The values before `index` as they were, those from it one slot up.
  have rd6 : ∀ j x, (l.insertIdx i y)[j]? = some x → j ≠ i →
      m6.read (.ptr hb (4 * j) 0) i32 = some (.int x) ∧ i32.admits (.int x) = true := by
    intro j x hx ne
    rw [List.getElem?_insertIdx] at hx
    by_cases lt : j < i
    · rw [ite_eq_left lt] at hx
      obtain ⟨r, a⟩ := ha.slot j x (by omega) (by rw [h.rep.2.2 j]; exact hx)
      refine ⟨?_, a⟩
      rw [outR (4 * j) i32 0 (Or.inl (by rw [i32_width]; omega)), rdI I5 _ _ _ hlt]
      exact r
    · rw [ite_eq_right lt, ite_eq_right ne] at hx
      have jl : j - 1 < l.length := by
        rcases Nat.lt_or_ge (j - 1) l.length with h' | h'
        · exact h'
        · rw [List.getElem?_eq_none h'] at hx; cases hx
      have := h.rep.1
      obtain ⟨r, a⟩ := ha.slot (j - 1) x (by omega) (by rw [h.rep.2.2]; exact hx)
      refine ⟨?_, a⟩
      have e1 : 4 * j = 0 + i * 4 + 1 * 4 + 4 * (j - 1 - i) := by omega
      rw [e1, cp (4 * (j - 1 - i)) i32 0 (by rw [i32_width]; omega),
        show 0 + i * 4 + 4 * (j - 1 - i) = 4 * (j - 1) by omega, rdI I5 _ _ _ hlt]
      exact r
  have rdJ : ∀ {m' : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (· = hb) M m' L' →
      (∀ r ∈ rs, Outside r.1 r.2 pb off .ptr) → m'.read (.ptr pb off 0) .ptr = M.read (.ptr pb off 0) .ptr :=
    fun I' o => by have := I'.keeps.read pb off 0 .ptr plt (fun e => hne e.symm) o; exact this
  have rootJ : ∀ {m' : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (· = hb) M m' L' → m'.Root pb n :=
    fun I' => I'.keeps.root pb n plt (fun e => hne e.symm) root
  have rdK : ∀ {m' : Mem} {L' : List Nat}, Inv [] (· = hb) M m' L' → ∀ o ty,
      m'.read (.ptr pb o 0) ty = M.read (.ptr pb o 0) ty :=
    fun I' o ty => I'.keeps.read pb o 0 ty plt (fun e => hne e.symm) (by simp)
  -- `live 24`, `items_ + index` into it.
  obtain ⟨m7, R7, x24, I7, n7, s7⟩ := ls (P := P) (o := o) (k := k) (b := 6) (i := 11) (x := 24) (ty := .ptr)
    (v := .ptr hb (0 + i * 4) 0) I6 rfl
    (by rw [g5 24 (by decide), g4 24 (by decide), g3 24 (by decide), g2 24 (by decide), g1 24 (by decide)]
        exact lx 24 (by decide) (by decide)) rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L5.set 24 m6.next) (b' := 6) (i' := 12) (mv6 v05 (by omega)) (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L5.set 24 m6.next) (b' := 6) (i' := 12) (mv6 (t5 v13 (by decide) (by decide) (by omega)
        (by omega) (by omega)) (by omega)) (List.getElem?_set_ne (by decide)) (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootJ I') (by rw [rdK I']; exact ri)
      have eh : ma.blocks hb = m6.blocks hb := by
        rw [d.own hb (Mem.Own.of_block_eq (e' hb (by omega) (by omega)) own6), e' hb (by omega) (by omega)]
      exact ⟨ma, rvalue_offset' op (v1'.of_block_eq (d.own _ v1'.own)).int
        (offset_scaled i 4 (by rw [eh]; exact own6.1) (by rw [eh, size6]; omega)), d⟩) rfl
  generalize hL7 : L5.set 24 m6.next = L7 at R7 x24 I7
  have g7 : ∀ y, y ≠ 24 → L7[y]? = L5[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have s7h : Sm m6 m7 hb := s7 hb (by omega) (by omega) own6
  have v07 := Val.sm (L' := L7) (b' := 6) (i' := 13) (mv6 v05 (by omega)) (g7 0 (by decide))
    (s7 _ (by omega) (by omega) (mv6 v05 (by omega)).own)
  have v27 := Val.sm (L' := L7) (b' := 6) (i' := 13) (mv6 v25 (by omega)) (g7 2 (by decide))
    (s7 _ (by omega) (by omega) (mv6 v25 (by omega)).own)
  have v17 := Val.sm (L' := L7) (b' := 6) (i' := 13) (mv6 (t5 v13 (by decide) (by decide) (by omega) (by omega)
    (by omega)) (by omega)) (g7 1 (by decide)) (s7 _ (by omega) (by omega)
      (mv6 (t5 v13 (by decide) (by decide) (by omega) (by omega) (by omega)) (by omega)).own)
  -- `std::construct_at(items_ + index, std::move(value))`.
  have ha7 : m7.operand (F insertFn L7 6 13) (.addr 2) = .ok (m7, .ptr (M.next + 2) 0 0) := by
    simp only [Mem.operand, v27.loc.1]; rfl
  have ev7 : m7.operands (F insertFn L7 6 13) [.copy (.var 24), .addr 2] =
      .ok (m7, [.ptr hb (0 + i * 4) 0, .ptr (M.next + 2) 0 0]) := by
    simp only [Mem.operands, x24.operand, ha7, Res.ok_bind, Res.pure_eq]
  have pre7 : ConstructPre (.ptr hb (0 + i * 4) 0) (.ptr (M.next + 2) 0 0) y m7
      [.ptr hb (0 + i * 4) 0, .ptr (M.next + 2) 0 0] :=
    ⟨I7.fresh, rfl, Mem.Root.canWrite s7h.own.root _, fun _ _ _ e => by cases e; rw [s7h.size, size6]; omega,
      v27.read, ay, v27.own.root.canRead 0, fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega⟩
  obtain ⟨n8, r8, m8, hp8, ha8⟩ := call_rule (o := o) (s := St m7 k (F insertFn L7 6 13))
    (construct_at_correct P (.ptr hb (0 + i * 4) 0) (.ptr (M.next + 2) 0 0) y) rfl rfl rfl ev7 fd.c pre7
  cases r8 with
  | trap => exact hp8.elim
  | unwind _ => exact hp8.elim
  | ret rv8 =>
  obtain ⟨-, ry, wr⟩ := hp8
  obtain ⟨k8, hs8⟩ := ha8.ret_ex
  have st8 : P.step o { mem := m8, made := k8, stack := [F insertFn L7 6 13], status := .ret rv8 } =
      St m8 k8 (F insertFn L7 6 14) := step_resume rfl
  have I8 : Inv [] (· = hb) M m8 L7 :=
    I7.call (KeepsOut.of_keeps_in wr.keeps fun _ _ _ e => by cases e; rfl) wr.dead wr.fresh wr.next
  have hn7 := I7.next
  have own8 : m8.Own hb := wr.keeps.own hb (by omega) s7h.own
  -- `++size_`.
  have v08 : Val m8 (F insertFn L7 6 14) 0 (M.next + 0) .ptr (.ptr pb off 0) :=
    Val.sm v07 rfl (Sm.of_keeps wr.keeps (by omega) v07.own fun _ _ _ e => by cases e; omega)
  have rs8 : m8.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by rw [rdK I8]; exact h.size
  obtain ⟨m8a, opZ, hlZ, rdZ, nxZ, -, othZ⟩ := operand_field v08.loc v08.own v08.read ((rootJ I8).canRead off) rs8
  obtain ⟨m9, hw9, hs9, rd9, root9, n9, o9⟩ := field_store (k := 16) (ty := u64)
    (v := .int ((v.size + 1 : Nat) : Int)) (v08.of_load hlZ) (load_keeps_root hlZ (rootJ I8))
    (by simp [u64_width]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have st9 : P.step o (St m8 k8 (F insertFn L7 6 14)) = St m9 k8 (F insertFn L7 6 15) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' (int_of_operand opZ) (int_const 1)
      (add_eval (b := 1) (by omega) (by omega) (by omega))) hw9)
  have I9 : Inv [(.ptr pb off 0, 32)] (· = hb) M m9 L7 :=
    ((I8.weaken (by simp) (by simp)).load hlZ).store (p := .ptr pb off 0) (n := 32) hs9 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
  have e98 : m9.blocks hb = m8.blocks hb := (o9 hb hne).trans (othZ hb hne)
  have rd98 : ∀ o ty, o + ty.width ≤ 16 ∨ 24 ≤ o → m9.read (.ptr pb (off + o) 0) ty = M.read (.ptr pb (off + o) 0) ty := by
    intro o ty ho
    have := ty.width_pos
    rw [read_store_disjoint hs9 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega), rdZ, rdK I8]
  -- The storage holds the list with `y` inserted.
  have ha9 : HeapArr m9 hb v'.raw := by
    refine ⟨Mem.Own.of_block_eq e98 own8, by rw [e98, wr.keeps.kind hb (by omega), s7h.kind, kind6],
      by rw [e98, (wr.keeps.root hb _ (by omega) s7h.own.root).2.1, s7h.size, size6, cap'], fun j x lt hx => ?_⟩
    rw [rep'.2.2 j] at hx
    rw [read_of_block_eq e98]
    by_cases ej : j = i
    · subst ej
      rw [List.getElem?_insertIdx_self, ite_eq_left (by rw [← h.rep.1]; omega)] at hx
      cases hx
      exact ⟨by rw [show 4 * j = 0 + j * 4 by omega]; exact ry, ay⟩
    · obtain ⟨r6, a⟩ := rd6 j x hx ej
      refine ⟨?_, a⟩
      rw [wr.keeps.read hb _ 0 i32 (by omega) fun _ _ _ e => by cases e; rw [i32_width]; exact Or.inr (by omega),
        s7h.read]
      exact r6
  have rq9 : m9.read (.ptr pb off 0) .ptr = M.read (.ptr pb off 0) .ptr := by
    have := rd98 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; exact this
  have vat9 : VecAt m9 pb off v' (l.insertIdx i y) := by
    refine ⟨rep', ⟨n, root9, fits⟩, ⟨q0, by rw [rq9]; exact rq0, adq0⟩, ⟨.ptr hb 0 0, ?_, Or.inr ⟨hb, rfl, hne, ha9⟩⟩,
      by rw [rd9, sz'], by rw [rd98 24 u64 (by simp), cap']; exact h.cap, by rw [cap']; exact h.bound⟩
    rw [rd98 8 .ptr (by simp [ptr_width])]; exact ri
  -- `live 25`, `atMut(index)` into it.
  have hm9 : M.next + 26 ≤ m9.next := by have := wr.next; omega
  have v09 : Val m9 (F insertFn L7 6 15) 0 (M.next + 0) .ptr (.ptr pb off 0) :=
    vmv (v08.of_load hlZ) rfl (o9 _ (by omega))
  have v19 : Val m9 (F insertFn L7 6 15) 1 (M.next + 1) u64 (.int i) :=
    vmv ((Val.sm (b' := 6) (i' := 14) v17 rfl (Sm.of_keeps wr.keeps (by omega) v17.own fun _ _ _ e => by cases e; omega)).of_load hlZ)
      rfl (o9 _ (by omega))
  obtain ⟨m10, st10, sl10, I10, n10, e10, -⟩ := live_val (P := P) (o := o) (k := k8) (fn := insertFn) (b := 6) (i := 15)
    (x := 25) (ty := .ptr) I9 rfl
    (by rw [g7 25 (by decide), g5 25 (by decide), g4 25 (by decide), g3 25 (by decide), g2 25 (by decide),
      g1 25 (by decide)]; exact lx 25 (by decide) (by decide)) rfl
  generalize hL10 : L7.set 25 m9.next = L10 at st10 sl10 I10
  have g10 : ∀ y, y ≠ 25 → L10[y]? = L7[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have v010 := vmv (L' := L10) (b' := 6) (i' := 16) v09 (g10 0 (by decide)) (e10 _ (by omega) (by omega))
  have v110 := vmv (L' := L10) (b' := 6) (i' := 16) v19 (g10 1 (by decide)) (e10 _ (by omega) (by omega))
  have hn9 := I9.next
  have vat10 : VecAt m10 pb off v' (l.insertIdx i y) :=
    vat9.of_eq (e10 _ (by omega) (by omega)) fun hb' ow => by
      unfold Owns at ow; rw [rd98 8 .ptr (by simp [ptr_width]), ri] at ow; cases ow
      exact e10 _ (by omega) (by omega)
  have ow10 : Owns m10 pb off hb := by
    unfold Owns; rw [read_of_block_eq (e10 _ (by omega) (by omega)), rd98 8 .ptr (by simp [ptr_width])]; exact ri
  obtain ⟨m11, k11, R11, x25, I11, -, -, m1', ⟨x, hb', -, -, ow', e', -, vat1, -⟩, ld1, o11⟩ :=
    call_set (P := P) (o := o) (k := k8) (U := .ptr hb (4 * i) 0) I10 sl10 (by omega) (by omega) rfl
      (by simp only [Mem.operands, v010.operand, v110.operand, Res.ok_bind, Res.pure_eq]) fd.m
      (atMut_correct P fd.r pb off v' (l.insertIdx i y) i) ⟨I10.fresh, rfl, vat10, ilt⟩
      (fun r m' hp => by
        cases r with
        | ret w =>
          cases w with
          | none => exact hp.elim
          | some w =>
            obtain ⟨x, hb', -, -, ow', rfl, -, -, ld⟩ := hp
            unfold Owns at ow' ow10; rw [ow10] at ow'; cases ow'
            exact ⟨rfl, ld⟩
        | trap =>
          obtain ⟨x, hx, -⟩ := (TbcDs.Vec.get_rep rep' i).1 (by
            have := h.rep.1; rw [List.length_insertIdx, ite_eq_left (by omega)]; omega)
          rw [hp.1] at hx; cases hx
        | unwind _ => exact hp.elim) rfl
  have ehb : hb' = hb := by
    unfold Owns at ow' ow10; rw [ow10] at ow'; cases ow'; rfl
  subst ehb
  have stE := step_ret' (P := P) (o := o) (k := k11) (more := []) (fr := F insertFn L10 6 17) rfl x25.operand
  have RF := (((R5'.step st6).step st7).trans R7).trans ⟨n8, hs8⟩ |>.step st8 |>.step st9 |>.step st10 |>.trans R11 |>.step stE
  refine RF.done (r := .ret (some (.ptr hb' (4 * i) 0))) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := I11.release (fr := F insertFn L10 6 17) rfl
  have hn10 := I10.next
  have rel : ∀ b, b < M.next → (m11.release (F insertFn L10 6 17)).blocks b = m1'.blocks b := fun b lt =>
    (release_low I11.above lt).trans (o11 b (by omega))
  have vF : VecAt (m11.release (F insertFn L10 6 17)) pb off v' (l.insertIdx i y) :=
    vat1.of_eq (rel pb plt) fun b ow => rel b ((h.owns_ne (by
      unfold Owns at ow ⊢; rw [ld1.read pb _ _ _ (by omega), read_of_block_eq (e10 _ (by omega) (by omega)),
        rd98 8 .ptr (by simp [ptr_width])] at ow; exact ow)).2.lt fresh)
  have owF : Owns (m11.release (F insertFn L10 6 17)) pb off hb' := by
    unfold Owns at ow10 ⊢; rw [read_of_block_eq (rel pb plt), ld1.read pb _ _ _ (by omega)]; exact ow10
  refine ⟨v', hb', hins, vF, owF, Or.inl ⟨room, ri, deadF⟩, rfl,
    VecAt.read_at vF owF (by rw [List.getElem?_insertIdx_self, ite_eq_left (by rw [← h.rep.1]; omega)]), ?_,
    kF.weaken (by simp) (fun b e => by subst e; exact ri), fun hb'' o ne => ?_, freshF,
    fun b le alv => (by rw [deadF b le] at alv; cases alv), nextF⟩
  · rw [read_of_block_eq (rel pb plt), ld1.read pb _ _ _ (by omega), read_of_block_eq (e10 _ (by omega) (by omega)), rq9]
  · unfold Owns at o; rw [ri] at o; cases o; exact absurd rfl ne

set_option maxHeartbeats 4000000 in
/-- Without room: storage of the grown capacity, the value constructed in its slot, the others relocated
around it, the old storage freed. -/
theorem full_path {P : Program} (fd : Finds P)
    {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} {i : Nat} {y : Int} {M m : Mem} {L : List Nat} {o : Oracle}
    {k : Nat} {vs0 : List Value}
    (fresh : M.Fresh) (h : VecAt M pb off v l) (ay : i32.admits (.int y) = true) (il : i < v.size)
    (full : v.size = v.raw.cap)
    (I : Inv [] (fun _ => False) M m L) (hm : M.next + 26 ≤ m.next)
    (v0 : Val m (F insertFn L 5 0) 0 (M.next + 0) .ptr (.ptr pb off 0))
    (v1 : Val m (F insertFn L 5 0) 1 (M.next + 1) u64 (.int i))
    (v2 : Val m (F insertFn L 5 0) 2 (M.next + 2) i32 (.int y))
    (lx : ∀ x, 7 ≤ x → x < 26 → L[x]? = some (M.next + x)) :
    Fin P o (St m k (F insertFn L 5 0)) (fun r m' => InsertPost pb off v l i y M vs0 r m' ∧
      (TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount → Granted o r)) := by
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨q0, rq0, adq0⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  obtain ⟨hb, rfl, hne, ha⟩ : ∃ hb, it = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr M hb v.raw := by
    rcases hi with ⟨-, c0⟩ | hi
    · omega
    · exact hi
  have hlt := ha.lt fresh
  have hm0 := I.next
  have ilt : i < 2 ^ 64 := by omega
  have rdI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) M m' L' → ∀ b o ty, b < M.next →
      m'.read (.ptr b o 0) ty = M.read (.ptr b o 0) ty := fun I' b o ty lt => I'.keeps.read b o 0 ty lt id (by simp)
  have rootI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) M m' L' → m'.Root pb n :=
    fun I' => I'.keeps.root pb n plt id root
  have haI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) M m' L' → HeapArr m' hb v.raw :=
    fun I' => ha.of_keepsOut I'.keeps hlt id (by simp)
  obtain ⟨v', hins, rep'⟩ := (TbcDs.Vec.insert_rep h.rep 16 true i y).1 (by rw [← h.rep.1]; omega)
  have cap' := insert_cap h.rep il hins
  rw [ite_eq_right (by omega)] at cap'
  have sz' : v'.size = v.size + 1 := by
    rw [rep'.1, List.length_insertIdx, ite_eq_left (by rw [← h.rep.1]; omega), h.rep.1]
  obtain ⟨g, hg⟩ : ∃ g, g = TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) := ⟨_, rfl⟩
  have gge : v.size + 1 ≤ g := hg ▸ TbcDs.Vec.grown_ge _ _ _
  have glt : g < 2 ^ 62 := by rw [hg]; simp only [TbcDs.Vec.grown]; omega
  -- `live 7`.
  obtain ⟨m1, st1, sl7, I1, n1, e1, -⟩ := live_val (P := P) (o := o) (k := k) (fn := insertFn) (b := 5) (i := 0)
    (x := 7) (ty := u64) I rfl (lx 7 (by decide) (by decide)) rfl
  generalize hL1 : L.set 7 m.next = L1 at st1 sl7 I1
  have g1 : ∀ y, y ≠ 7 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := vmv (L' := L1) (b' := 5) (i' := 1) v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v11 := vmv (L' := L1) (b' := 5) (i' := 1) v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  have v21 := vmv (L' := L1) (b' := 5) (i' := 1) v2 (g1 2 (by decide)) (e1 _ (by omega) (by omega))
  -- `live 8`, `1` into it.
  obtain ⟨m2, R2, x8, I2, n2, s2⟩ := ls (P := P) (o := o) (k := k) (fn := insertFn) (b := 5) (i := 1) (x := 8) (ty := u64)
    (v := .int 1) I1 rfl (by rw [g1 8 (by decide)]; exact lx 8 (by decide) (by decide)) rfl rfl
    (fun m' _ _ => ⟨m', rvalue_cast_eq (int_const 1) (Flow.wrap64 (a := 1) (by omega)), LD.refl _⟩)
    (Flow.holds64 (a := 1) (by omega))
  generalize hL2 : L1.set 8 m1.next = L2 at R2 x8 I2
  have g2 : ∀ y, y ≠ 8 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v02 := Val.sm (L' := L2) (b' := 5) (i' := 3) v01 (g2 0 (by decide)) (s2 _ (by omega) (by omega) v01.own)
  have v12 := Val.sm (L' := L2) (b' := 5) (i' := 3) v11 (g2 1 (by decide)) (s2 _ (by omega) (by omega) v11.own)
  have v22 := Val.sm (L' := L2) (b' := 5) (i' := 3) v21 (g2 2 (by decide)) (s2 _ (by omega) (by omega) v21.own)
  -- `live 9`, `size_ + 1` into it.
  obtain ⟨m3, R3, x9, I3, n3, s3⟩ := ls (P := P) (o := o) (k := k) (fn := insertFn) (b := 5) (i := 3) (x := 9) (ty := u64)
    (v := .int ((v.size + 1 : Nat) : Int)) I2 rfl (by rw [g2 9 (by decide), g1 9 (by decide)]; exact lx 9 (by decide) (by decide))
    rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L2.set 9 m2.next) (b' := 5) (i' := 4) v02 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have x8' := vmv (L' := L2.set 9 m2.next) (b' := 5) (i' := 4) x8 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I') (by rw [rdI I' _ _ _ plt]; exact h.size)
      exact ⟨ma, rvalue_binop' (int_of_operand op) (x8'.of_block_eq (d.own _ x8'.own)).int
        (add_eval (b := 1) (by omega) (by omega) (by omega)), d⟩)
    (Flow.holds64 (by omega))
  generalize hL3 : L2.set 9 m2.next = L3 at R3 x9 I3
  have g3 : ∀ y, y ≠ 9 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v03 := Val.sm (L' := L3) (b' := 5) (i' := 5) v02 (g3 0 (by decide)) (s3 _ (by omega) (by omega) v02.own)
  have v13 := Val.sm (L' := L3) (b' := 5) (i' := 5) v12 (g3 1 (by decide)) (s3 _ (by omega) (by omega) v12.own)
  have v23 := Val.sm (L' := L3) (b' := 5) (i' := 5) v22 (g3 2 (by decide)) (s3 _ (by omega) (by omega) v22.own)
  have sl73 : Slot m3 (F insertFn L3 5 5) 7 m.next u64 :=
    Slot.sm (Slot.sm (L' := L2) (b' := 5) (i' := 3) sl7 (g2 7 (by decide)) (s2 _ (by omega) (by omega) sl7.own))
      (g3 7 (by decide)) (s3 _ (by omega) (by omega) (s2 _ (by omega) (by omega) sl7.own).own)
  -- `grownCapacity(size_ + 1)` into `capacity`.
  obtain ⟨m4, k4, R4, x7, I4, nx4, s4, -⟩ := call_set (P := P) (o := o) (k := k) (U := .int (g : Int)) I3 sl73
    (by omega) (by omega) rfl
    (by simp only [Mem.operands, v03.operand, x9.operand, Res.ok_bind, Res.pure_eq]) fd.g
    (grow_correct P pb off v.raw.cap (v.size + 1))
    ⟨I3.fresh, rfl, ⟨n, rootI I3, fits⟩, by rw [rdI I3 _ _ _ plt]; exact h.cap, by omega, by omega⟩
    (fun r m' hp => by
      cases r with
      | ret w =>
        cases w with
        | none => exact hp.elim
        | some w => obtain ⟨rfl, ld⟩ := hp; exact ⟨by rw [hg], ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) (Flow.holds64 (by omega))
  have sv4 : ∀ {y c ty w}, Val m3 (F insertFn L3 5 5) y c ty w → c ≠ m.next → c < m3.next →
      Val m4 (F insertFn L3 5 6) y c ty w := fun hv ne lt => Val.sm hv rfl (s4 _ ne lt hv.own)
  -- `live 10`, `live 11`.
  obtain ⟨m5, st5, sl10, I5, n5, e5, -⟩ := live_val (P := P) (o := o) (k := k4) (fn := insertFn) (b := 5) (i := 6)
    (x := 10) (ty := .ptr) I4 rfl (by rw [g3 10 (by decide), g2 10 (by decide), g1 10 (by decide)]; exact lx 10 (by decide) (by decide)) rfl
  generalize hL5 : L3.set 10 m4.next = L5 at st5 sl10 I5
  have g5 : ∀ y, y ≠ 10 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m6, st6, sl11, I6, n6, e6, -⟩ := live_val (P := P) (o := o) (k := k4) (fn := insertFn) (b := 5) (i := 7)
    (x := 11) (ty := .ptr) I5 rfl
    (by rw [g5 11 (by decide), g3 11 (by decide), g2 11 (by decide), g1 11 (by decide)]; exact lx 11 (by decide) (by decide)) rfl
  generalize hL6 : L5.set 11 m5.next = L6 at st6 sl11 I6
  have g6 : ∀ y, y ≠ 11 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have sv6 : ∀ {y c ty w}, Val m4 (F insertFn L3 5 6) y c ty w → y ≠ 10 → y ≠ 11 → c ≠ M.next + 10 → c ≠ M.next + 11 →
      c < m4.next → Val m6 (F insertFn L6 5 8) y c ty w := fun hv h10 h11 n10 n11 lt =>
    vmv (vmv (L' := L5) (b' := 5) (i' := 7) hv (g5 _ h10) (e5 _ n10 (by omega))) (g6 _ h11) (e6 _ n11 (by omega))
  have v06 := sv6 (sv4 v03 (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega) (by omega)
  have v16 := sv6 (sv4 v13 (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega) (by omega)
  have v26 := sv6 (sv4 v23 (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega) (by omega)
  have x76 := sv6 x7 (by decide) (by decide) (by omega) (by omega) (by omega)
  have sl106 : Slot m6 (F insertFn L6 5 8) 10 m4.next .ptr := Slot.sm sl10 (g6 10 (by decide)) (Sm.of_eq sl10.own (e6 _ (by omega) (by omega)))
  have R6 : Reach P o (St m k (F insertFn L 5 0)) (St m6 k4 (F insertFn L6 5 8)) :=
    ((((Reach.one st1).trans R2).trans R3).trans R4).step st5 |>.step st6
  -- `allocate(capacity)` into `storage`.
  obtain ⟨nA, rA, mA, ⟨hpA, granted⟩, haA⟩ := call_rule_oracle (o := o) (s := St m6 k4 (F insertFn L6 5 8))
    (dest := some (.var 11)) (valloc_oracle P fd.malloc fd.a2 pb off g) rfl rfl rfl
    (by simp only [Mem.operands, v06.operand, x76.operand, Res.ok_bind, Res.pure_eq]) fd.a
    ⟨I6.fresh, rfl, ⟨n, rootI I6, by omega⟩, ⟨q0, by rw [rdI I6 _ _ _ plt]; exact rq0, adq0⟩, by omega⟩
  cases rA with
  | trap => exact hpA.elim
  | unwind e =>
    -- `malloc` gave null, or the count passed the maximum: the exception unwinds out of `insert`.
    obtain ⟨he, ld⟩ := hpA
    have hsA := haA.unwind_eq
    rw [unwindInto_out (fr := F insertFn L6 5 8) rfl] at hsA
    have IA : Inv [] (fun _ => False) M mA L6 := I6.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
    obtain ⟨kF, freshF, deadF, nextF⟩ := IA.release (fr := F insertFn L6 5 8) rfl
    refine (R6.trans ⟨nA, hsA⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨by omega, by omega, ?_, h.of_keepsAll kF.all fresh, kF.all, freshF, deadF, nextF⟩, by rw [← hg]; exact granted⟩
    rw [← hg]; exact he.symm
  | ret rvA =>
  cases rvA with
  | none => exact hpA.elim
  | some wA =>
  obtain ⟨-, al⟩ := hpA
  obtain ⟨kA, hsA⟩ := haA.ret_ex
  obtain ⟨hbN, -, rfl, -, -⟩ := al.result
  obtain ⟨IA, leN, ltN, blkN, hnN⟩ := Inv.allocV I6 al
  obtain ⟨m7, hw7, x11, o7, n7, f7, a7⟩ := (smvK (b' := 5) (i' := 8) sl11 al.keeps (by omega)).store (v := .ptr hbN 0 0) rfl
  have st7 : P.step o { mem := mA, made := kA, stack := [F insertFn L6 5 8], status := .ret (some (.ptr hbN 0 0)) } =
      St m7 kA (F insertFn L6 5 9) := step_resume_some rfl hw7
  have I7 : Inv [] (fun _ => False) M m7 (hbN :: L6) := IA.local_ (fun b lt => o7 b (by omega)) (f7 IA.fresh) a7 (by omega)
  have nAl := al.next
  have sm7 : ∀ c, c ≠ m5.next → c < m6.next → m6.Own c → Sm m6 m7 c := fun c ne lt ow =>
    have s1 := Sm.of_all al.keeps lt ow
    s1.trans (Sm.of_eq s1.own (o7 _ ne))
  have bN7 : m7.blocks hbN = Blk.fresh .heap (4 * g) := by rw [o7 _ (by omega), blkN]
  have ownN7 : m7.Own hbN := ⟨by rw [bN7]; rfl, by rw [bN7]; rfl⟩
  have v07 := Val.sm (b' := 5) (i' := 9) v06 rfl (sm7 _ (by omega) (by omega) v06.own)
  have v17 := Val.sm (b' := 5) (i' := 9) v16 rfl (sm7 _ (by omega) (by omega) v16.own)
  have v27 := Val.sm (b' := 5) (i' := 9) v26 rfl (sm7 _ (by omega) (by omega) v26.own)
  have x77 := Val.sm (b' := 5) (i' := 9) x76 rfl (sm7 _ (by omega) (by omega) x76.own)
  have sl107 := Slot.sm (b' := 5) (i' := 9) sl106 rfl (sm7 _ (by omega) (by omega) sl106.own)
  -- `tbc::raw(storage)` into `storage`'s pointer.
  obtain ⟨m8, k8, R8, x10, I8, nx8, s8, -⟩ := call_set (P := P) (o := o) (k := kA) (U := .ptr hbN 0 0) I7 sl107
    (by omega) (by omega) rfl (by simp only [Mem.operands, (vmv (b' := 5) (i' := 9) x11 rfl rfl).operand, Res.ok_bind,
      Res.pure_eq]) fd.r
    (raw_correct P (.ptr hbN 0 0)) ⟨I7.fresh, rfl, rfl⟩
    (fun r m' hp => by
      cases r with
      | ret w =>
        cases w with
        | none => exact hp.elim
        | some w => obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) rfl
  have sN8 : Sm m7 m8 hbN := s8 hbN (by omega) (by omega) ownN7
  have ownN8 := sN8.own
  have sizeN8 : (m8.blocks hbN).size = 4 * g := by rw [sN8.size, bN7]; rfl
  have kindN8 : (m8.blocks hbN).kind = .heap := by rw [sN8.kind, bN7]; rfl
  have v08 := Val.sm (b' := 5) (i' := 10) v07 rfl (s8 _ (by omega) (by omega) v07.own)
  have v18 := Val.sm (b' := 5) (i' := 10) v17 rfl (s8 _ (by omega) (by omega) v17.own)
  have v28 := Val.sm (b' := 5) (i' := 10) v27 rfl (s8 _ (by omega) (by omega) v27.own)
  have x78 := Val.sm (b' := 5) (i' := 10) x77 rfl (s8 _ (by omega) (by omega) x77.own)
  -- `live 12`, `storage + index` into it.
  obtain ⟨m9, R9, x12, I9, n9, s9⟩ := ls' (P := P) (o := o) (k := k8) (fn := insertFn) (b := 5) (i := 10) (x := 12)
    (ty := .ptr) (v := .ptr hbN (0 + i * 4) 0) I8 rfl
    (by rw [g6 12 (by decide), g5 12 (by decide), g3 12 (by decide), g2 12 (by decide), g1 12 (by decide)]
        exact lx 12 (by decide) (by decide)) rfl rfl
    (fun m' I' e' => by
      have x10' := vmv (L' := L6.set 12 m8.next) (b' := 5) (i' := 11) x10 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L6.set 12 m8.next) (b' := 5) (i' := 11) v18 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have eN := e' hbN (by omega) (by omega)
      exact ⟨m', rvalue_offset' x10'.operand v1'.int (offset_scaled i 4 (by rw [eN]; exact ownN8.1)
        (by rw [eN, sizeN8]; omega)), LD.refl _⟩) rfl
  generalize hL9 : L6.set 12 m8.next = L9 at R9 x12 I9
  have g9 : ∀ y, y ≠ 12 → L9[y]? = L6[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have sN9 : Sm m8 m9 hbN := s9 hbN (by omega) (by omega) ownN8
  have ownN9 := sN9.own
  have sizeN9 : (m9.blocks hbN).size = 4 * g := by rw [sN9.size, sizeN8]
  have kindN9 : (m9.blocks hbN).kind = .heap := by rw [sN9.kind, kindN8]
  have v09 := Val.sm (L' := L9) (b' := 5) (i' := 12) v08 (g9 0 (by decide)) (s9 _ (by omega) (by omega) v08.own)
  have v19 := Val.sm (L' := L9) (b' := 5) (i' := 12) v18 (g9 1 (by decide)) (s9 _ (by omega) (by omega) v18.own)
  have v29 := Val.sm (L' := L9) (b' := 5) (i' := 12) v28 (g9 2 (by decide)) (s9 _ (by omega) (by omega) v28.own)
  have x79 := Val.sm (L' := L9) (b' := 5) (i' := 12) x78 (g9 7 (by decide)) (s9 _ (by omega) (by omega) x78.own)
  have x109 := Val.sm (L' := L9) (b' := 5) (i' := 12) x10 (g9 10 (by decide)) (s9 _ (by omega) (by omega) x10.own)
  -- `std::construct_at(storage + index, std::move(value))`.
  have ha9 : m9.operand (F insertFn L9 5 12) (.addr 2) = .ok (m9, .ptr (M.next + 2) 0 0) := by
    simp only [Mem.operand, v29.loc.1]; rfl
  have pre9 : ConstructPre (.ptr hbN (0 + i * 4) 0) (.ptr (M.next + 2) 0 0) y m9
      [.ptr hbN (0 + i * 4) 0, .ptr (M.next + 2) 0 0] :=
    ⟨I9.fresh, rfl, Mem.Root.canWrite ownN9.root _, fun _ _ _ e => by cases e; rw [sizeN9]; omega,
      v29.read, ay, v29.own.root.canRead 0, fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega⟩
  obtain ⟨n10, r10, m10, hp10, ha10⟩ := call_rule (o := o) (s := St m9 k8 (F insertFn L9 5 12))
    (construct_at_correct P (.ptr hbN (0 + i * 4) 0) (.ptr (M.next + 2) 0 0) y) rfl rfl rfl
    (by simp only [Mem.operands, x12.operand, ha9, Res.ok_bind, Res.pure_eq]) fd.c pre9
  cases r10 with
  | trap => exact hp10.elim
  | unwind _ => exact hp10.elim
  | ret rv10 =>
  obtain ⟨-, ry, wr⟩ := hp10
  obtain ⟨k10, hs10⟩ := ha10.ret_ex
  have st10 : P.step o { mem := m10, made := k10, stack := [F insertFn L9 5 12], status := .ret rv10 } =
      St m10 k10 (F insertFn L9 5 13) := step_resume rfl
  have I10 : Inv [] (fun _ => False) M m10 (hbN :: L9) :=
    I9.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (wr.keeps.mono I9.next)
      fun _ _ _ e => by cases e; omega) (fun b lt d => wr.keeps.dead b lt d) wr.dead wr.fresh wr.next
  have nw := wr.next
  have sw : ∀ c, c ≠ hbN → c < m9.next → m9.Own c → Sm m9 m10 c := fun c ne lt ow =>
    Sm.of_keeps wr.keeps lt ow fun _ _ _ e => by cases e; exact ne
  have ownN10 := wr.keeps.own hbN (by omega) ownN9
  have sizeN10 : (m10.blocks hbN).size = 4 * g := by rw [(wr.keeps.root hbN _ (by omega) ownN9.root).2.1, sizeN9]
  have kindN10 : (m10.blocks hbN).kind = .heap := by rw [wr.keeps.kind hbN (by omega), kindN9]
  have v010 := Val.sm (b' := 5) (i' := 13) v09 rfl (sw _ (by omega) (by omega) v09.own)
  have v110 := Val.sm (b' := 5) (i' := 13) v19 rfl (sw _ (by omega) (by omega) v19.own)
  have x710 := Val.sm (b' := 5) (i' := 13) x79 rfl (sw _ (by omega) (by omega) x79.own)
  have x1010 := Val.sm (b' := 5) (i' := 13) x109 rfl (sw _ (by omega) (by omega) x109.own)
  -- `relocate(items_, index, storage)`.
  obtain ⟨ma, opa, da⟩ := opF v010 (rootI I10) (by rw [rdI I10 _ _ _ plt]; exact ri)
  have Ia := inv_ld I10 da
  have haa := haI Ia
  have eNa := da.own hbN ownN10
  have pre13 : RelocPre (.ptr hb 0 0) (.ptr hbN 0 0) i ma [.ptr hb 0 0, .int i, .ptr hbN 0 0] :=
    ⟨Ia.fresh, rfl, rfl, rfl, by omega, fun _ => ⟨hb, 0, 0, hbN, 0, 0, rfl, rfl, by omega, haa.own.root.canRead 0,
      Mem.Root.canWrite (Mem.Own.of_block_eq eNa ownN10).root 0, by rw [haa.size]; omega,
      by rw [eNa, sizeN10]; omega⟩⟩
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := call_rule (o := o) (s := St m10 k10 (F insertFn L9 5 13))
    (reloc_correct P fd.memcpy (.ptr hb 0 0) (.ptr hbN 0 0) i) rfl rfl rfl
    (by simp only [Mem.operands, opa, (v110.of_block_eq (da.own _ v110.own)).operand,
      (x1010.of_block_eq (da.own _ x1010.own)).operand, Res.ok_bind, Res.pure_eq]) fd.l pre13
  cases r11 with
  | trap => exact hp11.elim
  | unwind _ => exact hp11.elim
  | ret rv11 =>
  cases rv11 with
  | some _ => exact hp11.elim
  | none =>
  obtain ⟨cp1, kr1, -, fresh11, dead11, next11⟩ := hp11
  obtain ⟨k11, hs11⟩ := ha11.ret_ex
  have st11 : P.step o { mem := m11, made := k11, stack := [F insertFn L9 5 13], status := .ret none } =
      St m11 k11 (F insertFn L9 5 14) := step_resume rfl
  have I11 : Inv [] (fun _ => False) M m11 (hbN :: L9) :=
    Ia.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (kr1.mono Ia.next)
      fun _ _ _ e => by cases e; omega) (fun b lt d => kr1.dead b lt d) dead11 fresh11 next11
  have da1 := da.next
  have s11 : ∀ c, c ≠ hbN → c < m10.next → m10.Own c → Sm m10 m11 c := fun c ne lt ow =>
    (Sm.of_eq ow (da.own c ow)).trans (Sm.of_keeps kr1 (by omega) (Mem.Own.of_block_eq (da.own c ow) ow)
      fun _ _ _ e => by cases e; exact ne)
  have ownN11 := kr1.own hbN (by omega) (Mem.Own.of_block_eq eNa ownN10)
  have sizeN11 : (m11.blocks hbN).size = 4 * g := by
    rw [(kr1.root hbN _ (by omega) (Mem.Own.of_block_eq eNa ownN10).root).2.1, eNa, sizeN10]
  have kindN11 : (m11.blocks hbN).kind = .heap := by rw [kr1.kind hbN (by omega), eNa, kindN10]
  have cp1' : ∀ j, j + 4 ≤ 4 * i → m11.read (.ptr hbN j 0) i32 = M.read (.ptr hb j 0) i32 := fun j le => by
    have := cp1 hb 0 0 hbN 0 0 rfl rfl j i32 (by rw [i32_width]; exact le)
    simp only [Nat.zero_add] at this
    rw [this, rdI Ia _ _ _ hlt]
  have ry11 : m11.read (.ptr hbN (0 + i * 4) 0) i32 = some (.int y) := by
    rw [kr1.read hbN _ 0 i32 (by omega) fun _ _ _ e => by cases e; exact Or.inr (Or.inr (by omega)), read_of_block_eq eNa]
    exact ry
  have v011 := Val.sm (b' := 5) (i' := 14) v010 rfl (s11 _ (by omega) (by omega) v010.own)
  have v111 := Val.sm (b' := 5) (i' := 14) v110 rfl (s11 _ (by omega) (by omega) v110.own)
  have x711 := Val.sm (b' := 5) (i' := 14) x710 rfl (s11 _ (by omega) (by omega) x710.own)
  have x1011 := Val.sm (b' := 5) (i' := 14) x1010 rfl (s11 _ (by omega) (by omega) x1010.own)
  have hn11 := I11.next
  -- `live 13`, `items_ + index` into it.
  obtain ⟨m12, R12, x13, I12, n12, s12⟩ := ls' (P := P) (o := o) (k := k11) (fn := insertFn) (b := 5) (i := 14)
    (x := 13) (ty := .ptr) (v := .ptr hb (0 + i * 4) 0) I11 rfl
    (by rw [g9 13 (by decide), g6 13 (by decide), g5 13 (by decide), g3 13 (by decide), g2 13 (by decide),
        g1 13 (by decide)]; exact lx 13 (by decide) (by decide)) rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L9.set 13 m11.next) (b' := 5) (i' := 15) v011 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L9.set 13 m11.next) (b' := 5) (i' := 15) v111 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I') (by rw [rdI I' _ _ _ plt]; exact ri)
      have haA := haI (inv_ld I' d)
      exact ⟨ma, rvalue_offset' op (v1'.of_block_eq (d.own _ v1'.own)).int
        (offset_scaled i 4 haA.own.1 (by rw [haA.size]; omega)), d⟩) rfl
  generalize hL12 : L9.set 13 m11.next = L12 at R12 x13 I12
  have g12 : ∀ y, y ≠ 13 → L12[y]? = L9[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
  have sv12 : ∀ {y c ty w}, Val m11 (F insertFn L9 5 14) y c ty w → y ≠ 13 → c ≠ M.next + 13 → c < m11.next →
      Val m12 (F insertFn L12 5 16) y c ty w := fun hv hy ne lt => Val.sm hv (g12 _ hy) (s12 _ ne lt hv.own)
  -- `live 14`, `size_ - index` into it.
  obtain ⟨m13, R13, x14, I13, n13, s13⟩ := ls' (P := P) (o := o) (k := k11) (fn := insertFn) (b := 5) (i := 16)
    (x := 14) (ty := u64) (v := .int ((v.size - i : Nat) : Int)) I12 rfl
    (by rw [g12 14 (by decide), g9 14 (by decide), g6 14 (by decide), g5 14 (by decide), g3 14 (by decide),
        g2 14 (by decide), g1 14 (by decide)]; exact lx 14 (by decide) (by decide)) rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L12.set 14 m12.next) (b' := 5) (i' := 17) (sv12 v011 (by decide) (by omega) (by omega))
        (List.getElem?_set_ne (by decide)) (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L12.set 14 m12.next) (b' := 5) (i' := 17) (sv12 v111 (by decide) (by omega) (by omega))
        (List.getElem?_set_ne (by decide)) (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I') (by rw [rdI I' _ _ _ plt]; exact h.size)
      exact ⟨ma, rvalue_binop' (int_of_operand op) (v1'.of_block_eq (d.own _ v1'.own)).int
        (sub_eval (by omega) (by omega)), d⟩) (Flow.holds64 (by omega))
  generalize hL13 : L12.set 14 m12.next = L13 at R13 x14 I13
  have g13 : ∀ y, y ≠ 14 → L13[y]? = L12[y]? := fun y ne => by rw [← hL13, List.getElem?_set_ne (Ne.symm ne)]
  have sv13 : ∀ {y c ty w}, Val m11 (F insertFn L9 5 14) y c ty w → y ≠ 13 → y ≠ 14 → c ≠ M.next + 13 →
      c ≠ M.next + 14 → c < m11.next → Val m13 (F insertFn L13 5 18) y c ty w := fun hv hy hy' ne ne' lt =>
    have w := sv12 hv hy ne lt
    Val.sm w (g13 _ hy') (s13 _ ne' (by omega) w.own)
  have sN13 : Sm m11 m13 hbN :=
    (s12 hbN (by omega) (by omega) ownN11).trans (s13 hbN (by omega) (by omega) (s12 hbN (by omega) (by omega) ownN11).own)
  -- `live 15`, `storage + index` into it.
  obtain ⟨m14, R14, x15, I14, n14, s14⟩ := ls' (P := P) (o := o) (k := k11) (fn := insertFn) (b := 5) (i := 18)
    (x := 15) (ty := .ptr) (v := .ptr hbN (0 + i * 4) 0) I13 rfl
    (by rw [g13 15 (by decide), g12 15 (by decide), g9 15 (by decide), g6 15 (by decide), g5 15 (by decide),
        g3 15 (by decide), g2 15 (by decide), g1 15 (by decide)]; exact lx 15 (by decide) (by decide)) rfl rfl
    (fun m' I' e' => by
      have x10' := vmv (L' := L13.set 15 m13.next) (b' := 5) (i' := 19)
        (sv13 x1011 (by decide) (by decide) (by omega) (by omega) (by omega)) (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L13.set 15 m13.next) (b' := 5) (i' := 19)
        (sv13 v111 (by decide) (by decide) (by omega) (by omega) (by omega)) (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have eN := e' hbN (by omega) (by omega)
      exact ⟨m', rvalue_offset' x10'.operand v1'.int (offset_scaled i 4 (by rw [eN]; exact sN13.own.1)
        (by rw [eN, sN13.size, sizeN11]; omega)), LD.refl _⟩) rfl
  generalize hL14 : L13.set 15 m13.next = L14 at R14 x15 I14
  have g14 : ∀ y, y ≠ 15 → L14[y]? = L13[y]? := fun y ne => by rw [← hL14, List.getElem?_set_ne (Ne.symm ne)]
  have sN14 : Sm m11 m14 hbN := sN13.trans (s14 hbN (by omega) (by omega) sN13.own)
  -- `live 16`, `storage + index + 1` into it.
  obtain ⟨m15, R15, x16, I15, n15, s15⟩ := ls' (P := P) (o := o) (k := k11) (fn := insertFn) (b := 5) (i := 20)
    (x := 16) (ty := .ptr) (v := .ptr hbN (0 + i * 4 + 1 * 4) 0) I14 rfl
    (by rw [g14 16 (by decide), g13 16 (by decide), g12 16 (by decide), g9 16 (by decide), g6 16 (by decide),
        g5 16 (by decide), g3 16 (by decide), g2 16 (by decide), g1 16 (by decide)]; exact lx 16 (by decide) (by decide))
    rfl rfl
    (fun m' I' e' => by
      have x15' := vmv (L' := L14.set 16 m14.next) (b' := 5) (i' := 21) x15 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have eN := e' hbN (by omega) (by omega)
      exact ⟨m', rvalue_offset' x15'.operand (int_const 1) (offset_scaled 1 4 (by rw [eN]; exact sN14.own.1)
        (by rw [eN, sN14.size, sizeN11]; omega)), LD.refl _⟩) rfl
  generalize hL15 : L14.set 16 m14.next = L15 at R15 x16 I15
  have g15 : ∀ y, y ≠ 16 → L15[y]? = L14[y]? := fun y ne => by rw [← hL15, List.getElem?_set_ne (Ne.symm ne)]
  have sN15 : Sm m11 m15 hbN := sN14.trans (s15 hbN (by omega) (by omega) sN14.own)
  have sv15 : ∀ {y c ty w}, Val m13 (F insertFn L13 5 18) y c ty w → y ≠ 15 → y ≠ 16 → c ≠ M.next + 15 →
      c ≠ M.next + 16 → c < m13.next → Val m15 (F insertFn L15 5 22) y c ty w := fun hv hy hy' ne ne' lt =>
    have w := Val.sm (L' := L14) (b' := 5) (i' := 20) hv (g14 _ hy) (s14 _ ne lt hv.own)
    Val.sm w (g15 _ hy') (s15 _ ne' (by omega) w.own)
  have x1315 := sv15 (Val.sm (L' := L13) (b' := 5) (i' := 18) x13 (g13 13 (by decide)) (s13 _ (by omega) (by omega)
    x13.own)) (by decide) (by decide) (by omega) (by omega) (by omega)
  have x1415 := sv15 x14 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v015 := sv15 (sv13 v011 (by decide) (by decide) (by omega) (by omega) (by omega)) (by decide) (by decide)
    (by omega) (by omega) (by omega)
  have v115 := sv15 (sv13 v111 (by decide) (by decide) (by omega) (by omega) (by omega)) (by decide) (by decide)
    (by omega) (by omega) (by omega)
  have x715 := sv15 (sv13 x711 (by decide) (by decide) (by omega) (by omega) (by omega)) (by decide) (by decide)
    (by omega) (by omega) (by omega)
  have x1015 := sv15 (sv13 x1011 (by decide) (by decide) (by omega) (by omega) (by omega)) (by decide) (by decide)
    (by omega) (by omega) (by omega)
  have R15' : Reach P o (St m k (F insertFn L 5 0)) (St m15 k11 (F insertFn L15 5 22)) := by
    have a1 := ((R6.trans ⟨nA, hsA⟩).step st7).trans R8
    have a2 := ((a1.trans R9).trans ⟨n10, hs10⟩).step st10
    have a3 := ((a2.trans ⟨n11, hs11⟩).step st11).trans R12
    exact ((a3.trans R13).trans R14).trans R15
  -- `relocate(items_ + index, size_ - index, storage + index + 1)`.
  have ha15 := haI I15
  have pre22 : RelocPre (.ptr hb (0 + i * 4) 0) (.ptr hbN (0 + i * 4 + 1 * 4) 0) (v.size - i) m15
      [.ptr hb (0 + i * 4) 0, .int ((v.size - i : Nat) : Int), .ptr hbN (0 + i * 4 + 1 * 4) 0] :=
    ⟨I15.fresh, rfl, rfl, rfl, by omega, fun _ => ⟨hb, 0 + i * 4, 0, hbN, 0 + i * 4 + 1 * 4, 0, rfl, rfl, by omega,
      ha15.own.root.canRead _, Mem.Root.canWrite sN15.own.root _, by rw [ha15.size]; omega,
      by rw [sN15.size, sizeN11]; omega⟩⟩
  obtain ⟨n16, r16, m16, hp16, ha16⟩ := call_rule (o := o) (s := St m15 k11 (F insertFn L15 5 22))
    (reloc_correct P fd.memcpy (.ptr hb (0 + i * 4) 0) (.ptr hbN (0 + i * 4 + 1 * 4) 0) (v.size - i)) rfl rfl rfl
    (by simp only [Mem.operands, x1315.operand, x1415.operand, x16.operand, Res.ok_bind, Res.pure_eq]) fd.l pre22
  cases r16 with
  | trap => exact hp16.elim
  | unwind _ => exact hp16.elim
  | ret rv16 =>
  cases rv16 with
  | some _ => exact hp16.elim
  | none =>
  obtain ⟨cp2, kr2, -, fresh16, dead16, next16⟩ := hp16
  obtain ⟨k16, hs16⟩ := ha16.ret_ex
  have st16 : P.step o { mem := m16, made := k16, stack := [F insertFn L15 5 22], status := .ret none } =
      St m16 k16 (F insertFn L15 5 23) := step_resume rfl
  have I16 : Inv [] (fun _ => False) M m16 (hbN :: L15) :=
    I15.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (kr2.mono I15.next)
      fun _ _ _ e => by cases e; omega) (fun b lt d => kr2.dead b lt d) dead16 fresh16 next16
  have hn15 := I15.next
  have s16 : ∀ c, c ≠ hbN → c < m15.next → m15.Own c → Sm m15 m16 c := fun c ne lt ow =>
    Sm.of_keeps kr2 lt ow fun _ _ _ e => by cases e; exact ne
  have ownN16 := kr2.own hbN (by omega) sN15.own
  have sizeN16 : (m16.blocks hbN).size = 4 * g := by
    rw [(kr2.root hbN _ (by omega) sN15.own.root).2.1, sN15.size, sizeN11]
  have kindN16 : (m16.blocks hbN).kind = .heap := by rw [kr2.kind hbN (by omega), sN15.kind, kindN11]
  -- The new storage: the values before `index` copied, `y` at it, the others one slot up.
  have rlo16 : ∀ j, j < i → m16.read (.ptr hbN (4 * j) 0) i32 = M.read (.ptr hb (4 * j) 0) i32 := fun j lt => by
    rw [kr2.read hbN _ 0 i32 (by omega) fun _ _ _ e => by cases e; rw [i32_width]; exact Or.inr (Or.inl (by omega)),
      sN15.read, cp1' (4 * j) (by omega)]
  have rmid16 : m16.read (.ptr hbN (0 + i * 4) 0) i32 = some (.int y) := by
    rw [kr2.read hbN _ 0 i32 (by omega) fun _ _ _ e => by cases e; rw [i32_width]; exact Or.inr (Or.inl (by omega)),
      sN15.read]
    exact ry11
  have rhi16 : ∀ j, i < j → j ≤ v.size → m16.read (.ptr hbN (4 * j) 0) i32 = M.read (.ptr hb (4 * (j - 1)) 0) i32 :=
    fun j lt le => by
      have := cp2 hb (0 + i * 4) 0 hbN (0 + i * 4 + 1 * 4) 0 rfl rfl (4 * (j - 1 - i)) i32 (by rw [i32_width]; omega)
      rw [show 0 + i * 4 + 1 * 4 + 4 * (j - 1 - i) = 4 * j by omega, show 0 + i * 4 + 4 * (j - 1 - i) = 4 * (j - 1) by omega,
        rdI I15 _ _ _ hlt] at this
      exact this
  have v016 := Val.sm (b' := 5) (i' := 23) v015 rfl (s16 _ (by omega) (by omega) v015.own)
  have v116 := Val.sm (b' := 5) (i' := 23) v115 rfl (s16 _ (by omega) (by omega) v115.own)
  have x716 := Val.sm (b' := 5) (i' := 23) x715 rfl (s16 _ (by omega) (by omega) x715.own)
  have x1016 := Val.sm (b' := 5) (i' := 23) x1015 rfl (s16 _ (by omega) (by omega) x1015.own)
  -- `deallocate(items_, capacity_)`.
  obtain ⟨ma', opa', da'⟩ := opF v016 (rootI I16) (by rw [rdI I16 _ _ _ plt]; exact ri)
  have Ia' := inv_ld I16 da'
  obtain ⟨mb, opb, db⟩ := opF (v016.of_block_eq (da'.own _ v016.own)) (rootI Ia') (by rw [rdI Ia' _ _ _ plt]; exact h.cap)
  have Ib := inv_ld Ia' db
  have hab := haI Ib
  have preD : DeallocPre pb off (.ptr hb 0 0) v.raw.cap mb [.ptr pb off 0, .ptr hb 0 0, .int v.raw.cap] :=
    ⟨Ib.fresh, rfl, ⟨n, rootI Ib, by omega⟩, ⟨q0, by rw [rdI Ib _ _ _ plt]; exact rq0, adq0⟩, by omega,
      Or.inr ⟨hb, 0, rfl, hab.heap, Mem.Root.canWrite hab.own.root 0⟩, fun hb' t e => by cases e; exact hne⟩
  obtain ⟨n17, r17, m17, hp17, ha17⟩ := call_rule (o := o) (s := St m16 k16 (F insertFn L15 5 23))
    (dealloc_correct P fd.free fd.f2 pb off (.ptr hb 0 0) v.raw.cap) rfl rfl rfl
    (by simp only [Mem.operands, v016.operand, opa', opb, Res.ok_bind, Res.pure_eq]) fd.d preD
  cases r17 with
  | trap => exact hp17.elim
  | unwind _ => exact hp17.elim
  | ret rv17 =>
  cases rv17 with
  | some _ => exact hp17.elim
  | none =>
  obtain ⟨kdD, freedD, freshD, deadD, nextD⟩ := hp17
  obtain ⟨k17, hs17⟩ := ha17.ret_ex
  have st17 : P.step o { mem := m17, made := k17, stack := [F insertFn L15 5 23], status := .ret none } =
      St m17 k17 (F insertFn L15 5 24) := step_resume rfl
  have gone_owns : ∀ b, Gone (.ptr hb 0 0) b → Owns M pb off b := fun b gg => by
    obtain ⟨_, _, e⟩ := gg; cases e; exact ri
  have ngN : ∀ c, c ≠ hb → ¬Gone (.ptr hb 0 0) c := fun c ne gg => by obtain ⟨_, _, e⟩ := gg; cases e; exact ne rfl
  have I17 : Inv [] (Owns M pb off) M m17 (hbN :: L15) :=
    (Ib.weaken (by simp) (by simp)).call (kdD.weaken (by simp) gone_owns) deadD freshD nextD
  have nb := db.next
  have na := da'.next
  have s17 : ∀ c, c ≠ hb → c < m16.next → m16.Own c → Sm m16 m17 c := fun c ne lt ow =>
    have e1 : mb.blocks c = m16.blocks c := (db.own c (Mem.Own.of_block_eq (da'.own c ow) ow)).trans (da'.own c ow)
    (Sm.of_eq ow e1).trans (Sm.of_keepsOut kdD (by omega) (ngN c ne) (Mem.Own.of_block_eq e1 ow))
  have nhb : ¬Owns M pb off pb := fun o => (h.owns_ne o).1 rfl
  have hn16 := I16.next
  have dead17 : (m17.blocks hb).alive = false := freedD hb ⟨0, 0, rfl⟩
  have v017 := Val.sm (b' := 5) (i' := 24) v016 rfl (s17 _ (by omega) (by omega) v016.own)
  have v117 := Val.sm (b' := 5) (i' := 24) v116 rfl (s17 _ (by omega) (by omega) v116.own)
  have x717 := Val.sm (b' := 5) (i' := 24) x716 rfl (s17 _ (by omega) (by omega) x716.own)
  have x1017 := Val.sm (b' := 5) (i' := 24) x1016 rfl (s17 _ (by omega) (by omega) x1016.own)
  have sN17 : Sm m16 m17 hbN := s17 hbN (by omega) (by omega) ownN16
  -- `live 17`, `tbc::raw(storage)` into it.
  obtain ⟨m18, st18, sl17, I18, n18, e18⟩ := live_val' (P := P) (o := o) (k := k17) (fn := insertFn) (b := 5) (i := 24)
    (x := 17) (ty := .ptr) I17 rfl
    (by rw [g15 17 (by decide), g14 17 (by decide), g13 17 (by decide), g12 17 (by decide), g9 17 (by decide),
        g6 17 (by decide), g5 17 (by decide), g3 17 (by decide), g2 17 (by decide), g1 17 (by decide)]
        exact lx 17 (by decide) (by decide)) rfl
  generalize hL18 : L15.set 17 m17.next = L18 at st18 sl17 I18
  have g18 : ∀ y, y ≠ 17 → L18[y]? = L15[y]? := fun y ne => by rw [← hL18, List.getElem?_set_ne (Ne.symm ne)]
  have hn17 := I17.next
  have v018 := vmv (L' := L18) (b' := 5) (i' := 25) v017 (g18 0 (by decide)) (e18 _ (by omega) (by omega))
  have v118 := vmv (L' := L18) (b' := 5) (i' := 25) v117 (g18 1 (by decide)) (e18 _ (by omega) (by omega))
  have x718 := vmv (L' := L18) (b' := 5) (i' := 25) x717 (g18 7 (by decide)) (e18 _ (by omega) (by omega))
  have x1018 := vmv (L' := L18) (b' := 5) (i' := 25) x1017 (g18 10 (by decide)) (e18 _ (by omega) (by omega))
  obtain ⟨m19, k19, R19, x17, I19, nx19, s19, m19r, -, ld19, o19⟩ := call_set (P := P) (o := o) (k := k17)
    (U := .ptr hbN 0 0) I18 sl17 (by omega) (by omega) rfl
    (by simp only [Mem.operands, x1018.operand, Res.ok_bind, Res.pure_eq]) fd.r (raw_correct P (.ptr hbN 0 0))
    ⟨I18.fresh, rfl, rfl⟩
    (fun r m' hp => by
      cases r with
      | ret w =>
        cases w with
        | none => exact hp.elim
        | some w => obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) rfl
  have sN19 : Sm m17 m19 hbN :=
    (Sm.of_eq sN17.own (e18 hbN (by omega) (by omega))).trans (s19 hbN (by omega) (by omega)
      (Mem.Own.of_block_eq (e18 hbN (by omega) (by omega)) sN17.own))
  have v019 := Val.sm (b' := 5) (i' := 26) v018 rfl (s19 _ (by omega) (by omega) v018.own)
  have v119 := Val.sm (b' := 5) (i' := 26) v118 rfl (s19 _ (by omega) (by omega) v118.own)
  have x719 := Val.sm (b' := 5) (i' := 26) x718 rfl (s19 _ (by omega) (by omega) x718.own)
  have hn18 := I18.next
  -- `items_ = storage`, `capacity_ = capacity`, `++size_`.
  have root19 : m19.Root pb n := I19.keeps.root pb n plt nhb root
  have rd19 : ∀ o ty, m19.read (.ptr pb (off + o) 0) ty = M.read (.ptr pb (off + o) 0) ty := fun o ty =>
    I19.keeps.read pb _ 0 ty plt nhb (by simp)
  obtain ⟨m20, hw20, hs20, rd20, root20, n20, o20⟩ := field_store (k := 8) (ty := .ptr) (v := .ptr hbN 0 0) v019 root19
    (by simp [MemTy.width]; omega) rfl
  have st20 : P.step o (St m19 k19 (F insertFn L18 5 26)) = St m20 k19 (F insertFn L18 5 27) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use x17.operand) hw20)
  have I20 : Inv [(.ptr pb off 0, 32)] (Owns M pb off) M m20 (hbN :: L18) :=
    (I19.weaken (by simp) (by simp)).store (p := .ptr pb off 0) (n := 32) hs20 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have v020 : Val m20 (F insertFn L18 5 27) 0 (M.next + 0) .ptr (.ptr pb off 0) := vmv v019 rfl (o20 _ (by omega))
  have x720 : Val m20 (F insertFn L18 5 27) 7 m.next u64 (.int g) := vmv x719 rfl (o20 _ (by omega))
  obtain ⟨m21, hw21, hs21, rd21, root21, n21, o21⟩ := field_store (k := 24) (ty := u64) (v := .int g) v020 root20
    (by simp [u64_width]; omega) (Flow.holds64 (by omega))
  have st21 : P.step o (St m20 k19 (F insertFn L18 5 27)) = St m21 k19 (F insertFn L18 5 28) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use x720.operand) hw21)
  have I21 : Inv [(.ptr pb off 0, 32)] (Owns M pb off) M m21 (hbN :: L18) :=
    I20.store (p := .ptr pb off 0) (n := 32) hs21 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
  have v021 : Val m21 (F insertFn L18 5 28) 0 (M.next + 0) .ptr (.ptr pb off 0) := vmv v020 rfl (o21 _ (by omega))
  have rs21 : m21.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
    rw [read_store_disjoint hs21 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega),
      read_store_disjoint hs20 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width, ptr_width]; omega),
      rd19]
    exact h.size
  obtain ⟨m21a, opZ, hlZ, rdZ, nxZ, -, othZ⟩ := operand_field v021.loc v021.own v021.read (root21.canRead off) rs21
  obtain ⟨m22, hw22, hs22, rd22, root22, n22, o22⟩ := field_store (k := 16) (ty := u64)
    (v := .int ((v.size + 1 : Nat) : Int)) (v021.of_load hlZ) (load_keeps_root hlZ root21) (by simp [u64_width]; omega)
    (Flow.holds64 (by omega))
  have st22 : P.step o (St m21 k19 (F insertFn L18 5 28)) = St m22 k19 (F insertFn L18 5 29) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' (int_of_operand opZ) (int_const 1)
      (add_eval (b := 1) (by omega) (by omega) (by omega))) hw22)
  have I22 : Inv [(.ptr pb off 0, 32)] (Owns M pb off) M m22 (hbN :: L18) :=
    (I21.load hlZ).store (p := .ptr pb off 0) (n := 32) hs22 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
  have e2219 : ∀ c, c ≠ pb → m22.blocks c = m19.blocks c := fun c ne => by
    rw [o22 c ne, othZ c ne, o21 c ne, o20 c ne]
  have rdP : ∀ o ty, o + ty.width ≤ 8 → m22.read (.ptr pb (off + o) 0) ty = M.read (.ptr pb (off + o) 0) ty := by
    intro o ty ho
    have := ty.width_pos
    rw [read_store_disjoint hs22 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega), rdZ,
      read_store_disjoint hs21 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega),
      read_store_disjoint hs20 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [ptr_width]; omega), rd19]
  have r8_22 : m22.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hbN 0 0) := by
    rw [read_store_disjoint hs22 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width, ptr_width]; omega),
      rdZ, read_store_disjoint hs21 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width, ptr_width]; omega)]
    exact rd20
  have r24_22 : m22.read (.ptr pb (off + 24) 0) u64 = some (.int g) := by
    rw [read_store_disjoint hs22 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega), rdZ]
    exact rd21
  -- The `Vec` in its new storage.
  have sN22 : Sm m16 m22 hbN := (sN17.trans sN19).trans (Sm.of_eq sN19.own (e2219 hbN (by omega)))
  have ha22 : HeapArr m22 hbN v'.raw := by
    refine ⟨sN22.own, by rw [sN22.kind, kindN16], by rw [sN22.size, sizeN16, cap', hg], fun j x lt hx => ?_⟩
    rw [rep'.2.2 j, List.getElem?_insertIdx] at hx
    rw [sN22.read]
    by_cases jl : j < i
    · rw [ite_eq_left jl] at hx
      obtain ⟨r, a⟩ := ha.slot j x (by omega) (by rw [h.rep.2.2 j]; exact hx)
      exact ⟨by rw [rlo16 j jl]; exact r, a⟩
    · rw [ite_eq_right jl] at hx
      by_cases ej : j = i
      · subst ej
        rw [ite_eq_left rfl, ite_eq_left (by rw [← h.rep.1]; omega)] at hx
        cases hx
        exact ⟨by rw [show 4 * j = 0 + j * 4 by omega]; exact rmid16, ay⟩
      · rw [ite_eq_right ej] at hx
        have jl' : j - 1 < l.length := by
          rcases Nat.lt_or_ge (j - 1) l.length with h' | h'
          · exact h'
          · rw [List.getElem?_eq_none h'] at hx; cases hx
        have := h.rep.1
        obtain ⟨r, a⟩ := ha.slot (j - 1) x (by omega) (by rw [h.rep.2.2]; exact hx)
        exact ⟨by rw [rhi16 j (by omega) (by omega)]; exact r, a⟩
  have vat22 : VecAt m22 pb off v' (l.insertIdx i y) := by
    have rq : m22.read (.ptr pb off 0) .ptr = some q0 := by
      have := rdP 0 .ptr (by simp [MemTy.width]); rw [Nat.add_zero] at this; rw [this]; exact rq0
    refine ⟨rep', ⟨n, root22, fits⟩, ⟨q0, rq, adq0⟩, ⟨.ptr hbN 0 0, r8_22, Or.inr ⟨hbN, rfl, by omega, ha22⟩⟩,
      by rw [rd22, sz'], by rw [r24_22, cap', hg], by rw [cap', ← hg]; exact al.small⟩
  -- `live 18`, `atMut(index)` into it.
  have v022 : Val m22 (F insertFn L18 5 29) 0 (M.next + 0) .ptr (.ptr pb off 0) := vmv (v021.of_load hlZ) rfl (o22 _ (by omega))
  have v122 : Val m22 (F insertFn L18 5 29) 1 (M.next + 1) u64 (.int i) :=
    vmv v119 rfl (e2219 _ (by omega))
  obtain ⟨m23, st23, sl18, I23, n23, e23⟩ := live_val' (P := P) (o := o) (k := k19) (fn := insertFn) (b := 5) (i := 29)
    (x := 18) (ty := .ptr) I22 rfl
    (by rw [g18 18 (by decide), g15 18 (by decide), g14 18 (by decide), g13 18 (by decide), g12 18 (by decide),
        g9 18 (by decide), g6 18 (by decide), g5 18 (by decide), g3 18 (by decide), g2 18 (by decide),
        g1 18 (by decide)]; exact lx 18 (by decide) (by decide)) rfl
  generalize hL23 : L18.set 18 m22.next = L23 at st23 sl18 I23
  have g23 : ∀ y, y ≠ 18 → L23[y]? = L18[y]? := fun y ne => by rw [← hL23, List.getElem?_set_ne (Ne.symm ne)]
  have hn22 := I22.next
  have hm22 : M.next + 26 ≤ m22.next := by
    have := wr.next; have := ld19.next; omega
  have v023 := vmv (L' := L23) (b' := 5) (i' := 30) v022 (g23 0 (by decide)) (e23 _ (by omega) (by omega))
  have v123 := vmv (L' := L23) (b' := 5) (i' := 30) v122 (g23 1 (by decide)) (e23 _ (by omega) (by omega))
  have vat23 : VecAt m23 pb off v' (l.insertIdx i y) :=
    vat22.of_eq (e23 _ (by omega) (by omega)) fun hb' ow => by
      unfold Owns at ow; rw [r8_22] at ow; cases ow; exact e23 _ (by omega) (by omega)
  have ow23 : Owns m23 pb off hbN := by unfold Owns; rw [read_of_block_eq (e23 _ (by omega) (by omega))]; exact r8_22
  obtain ⟨m24, k24, R24, x18, I24, -, -, m1', ⟨x, hb', -, -, ow', e', -, vat1, -⟩, ld1, o24⟩ :=
    call_set (P := P) (o := o) (k := k19) (U := .ptr hbN (4 * i) 0) I23 sl18 (by omega) (by omega) rfl
      (by simp only [Mem.operands, v023.operand, v123.operand, Res.ok_bind, Res.pure_eq]) fd.m
      (atMut_correct P fd.r pb off v' (l.insertIdx i y) i) ⟨I23.fresh, rfl, vat23, ilt⟩
      (fun r m' hp => by
        cases r with
        | ret w =>
          cases w with
          | none => exact hp.elim
          | some w =>
            obtain ⟨x, hb', -, -, ow', rfl, -, -, ld⟩ := hp
            unfold Owns at ow' ow23; rw [ow23] at ow'; cases ow'
            exact ⟨rfl, ld⟩
        | trap =>
          obtain ⟨x, hx, -⟩ := (TbcDs.Vec.get_rep rep' i).1 (by
            have := h.rep.1; rw [List.length_insertIdx, ite_eq_left (by omega)]; omega)
          rw [hp.1] at hx; cases hx
        | unwind _ => exact hp.elim) rfl
  have ehb : hb' = hbN := by
    unfold Owns at ow' ow23; rw [ow23] at ow'; cases ow'; rfl
  subst ehb
  have stE := step_ret' (P := P) (o := o) (k := k24) (more := []) (fr := F insertFn L23 5 31) rfl x18.operand
  have RF : Reach P o (St m k (F insertFn L 5 0))
      { mem := m24.release (F insertFn L23 5 31), made := k24, stack := [], status := .ret (some (.ptr hb' (4 * i) 0)) } := by
    have a1 := (((R15'.trans ⟨n16, hs16⟩).step st16).trans ⟨n17, hs17⟩).step st17
    have a2 := (((a1.step st18).trans R19).step st20).step st21
    exact (((a2.step st22).step st23).trans R24).step stE
  refine RF.done (r := .ret (some (.ptr hb' (4 * i) 0))) ⟨rfl, rfl⟩ ⟨?_, fun _ _ _ he => by cases he⟩
  -- What the frame leaves: the new storage alive, the old one freed.
  have nL9 : hb' ∉ L9 := hL9 ▸ Inv.not_mem_set hnN (by omega)
  have nL12 : hb' ∉ L12 := hL12 ▸ Inv.not_mem_set nL9 (by omega)
  have nL13 : hb' ∉ L13 := hL13 ▸ Inv.not_mem_set nL12 (by omega)
  have nL14 : hb' ∉ L14 := hL14 ▸ Inv.not_mem_set nL13 (by omega)
  have nL15 : hb' ∉ L15 := hL15 ▸ Inv.not_mem_set nL14 (by omega)
  have nL18 : hb' ∉ L18 := hL18 ▸ Inv.not_mem_set nL15 (by omega)
  have nL23 : hb' ∉ L23 := hL23 ▸ Inv.not_mem_set nL18 (by omega)
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := I24.release_but (fr := F insertFn L23 5 31) rfl nL23
  have hn23 := I23.next
  have rel : ∀ b, b < M.next → (m24.release (F insertFn L23 5 31)).blocks b = m1'.blocks b := fun b lt =>
    (release_low (fun b hb => I24.above b (List.mem_cons_of_mem _ hb)) lt).trans (o24 b (by omega))
  have relN : (m24.release (F insertFn L23 5 31)).blocks hb' = m1'.blocks hb' := bF.trans (o24 _ (by omega))
  have ow1 : Owns m1' pb off hb' := by unfold Owns at ow23 ⊢; rw [ld1.read pb _ _ _ (by omega)]; exact ow23
  have vF : VecAt (m24.release (F insertFn L23 5 31)) pb off v' (l.insertIdx i y) :=
    vat1.of_eq (rel pb plt) fun b ow => by
      unfold Owns at ow ow1; rw [ow1] at ow; cases ow; exact relN
  have owF : Owns (m24.release (F insertFn L23 5 31)) pb off hb' := by
    unfold Owns at ow1 ⊢; rw [read_of_block_eq (rel pb plt)]; exact ow1
  refine ⟨v', hb', hins, vF, owF, Or.inr ⟨by omega, by omega⟩, rfl,
    VecAt.read_at vF owF (by rw [List.getElem?_insertIdx_self, ite_eq_left (by rw [← h.rep.1]; omega)]), ?_,
    kF.weaken (by simp) (fun _ o => o), fun hb'' o ne => ?_, freshF, fun b le alv => ?_, nextF⟩
  · rw [read_of_block_eq (rel pb plt), ld1.read pb _ _ _ (by omega), read_of_block_eq (e23 _ (by omega) (by omega))]
    have := rdP 0 .ptr (by simp [MemTy.width]); rw [Nat.add_zero] at this; exact this
  · unfold Owns at o; rw [ri] at o; cases o
    rw [rel _ hlt]
    have d19 : (m19.blocks hb).alive = false :=
      ld19.dead hb (by omega) (by rw [e18 hb (by omega) (by omega)]; exact dead17) |> fun d => by
        rw [o19 hb (by omega)]; exact d
    have d23 : (m23.blocks hb).alive = false := by
      rw [e23 hb (by omega) (by omega), e2219 hb hne]; exact d19
    exact ld1.dead hb (by omega) d23
  · by_cases e : b = hb'
    · exact e
    · rw [deadF b le e] at alv; cases alv

/-! ## `insert` -/

set_option maxHeartbeats 3200000 in
/-- `insert(index, value)`'s triple, and under an oracle that `Grants` it throws only when the grown count
passes the maximum. -/
theorem insert_oracle (P : Program) (fd : Finds P) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat)
    (y : Int) :
    TripleO P insertFn (InsertPre pb off v l i y)
      (fun o m vs r m' => InsertPost pb off v l i y m vs r m' ∧
        (TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount → Granted o r)) := by
  intro orc M vs k ⟨fresh, hvs, h, ilt, ay⟩
  subst hvs
  show Fin P orc _ (fun r m' => InsertPost pb off v l i y M _ r m' ∧
    (TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount → Granted orc r))
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : insertFn.accepts [.ptr pb off 0, .int i, .int y] = true := by
    simp only [Func.accepts, insertFn]
    simp [MemTy.admits, TbcCore.IntTy.holds] at ay ⊢
    omega
  let L0 := List.range' M.next 26
  let mE := (M.allocLocals insertFn.locals [.ptr pb off 0, .int i, .int y]).1
  have R0 : Reach P orc (insertFn.call M [.ptr pb off 0, .int i, .int y] k) (St mE k (F insertFn L0 0 0)) :=
    ⟨0, by rw [enter_call k acc]; rfl⟩
  have nE : mE.next = M.next + 26 := by rw [enter_next]; rfl
  have v0 : Val mE (F insertFn L0 0 0) 0 (M.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE (F insertFn L0 0 0) 1 (M.next + 1) u64 (.int i) := enter_param rfl rfl
  have v2 : Val mE (F insertFn L0 0 0) 2 (M.next + 2) i32 (.int y) := enter_param rfl rfl ay
  have I0 : Inv [] (fun _ => False) M mE L0 := Inv.enter fresh
  have lL0 : ∀ x, x < 26 → L0[x]? = some (M.next + x) := fun x hx => by
    simp only [L0, List.getElem?_range', hx, Nat.one_mul]
  have rdI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) M m' L' → ∀ o ty,
      m'.read (.ptr pb o 0) ty = M.read (.ptr pb o 0) ty := fun I' o ty => I'.keeps.read pb o 0 ty plt id (by simp)
  have rootI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) M m' L' → m'.Root pb n :=
    fun I' => I'.keeps.root pb n plt id root
  -- `live 3`, `index <= size_` into it.
  obtain ⟨m1, R1, v31, I1, n1, s1⟩ := ls (P := P) (o := orc) (k := k) (b := 0) (i := 0) (x := 3) (ty := bool)
    (v := .int (if i ≤ v.size then 1 else 0)) I0 rfl (lL0 3 (by decide)) rfl rfl
    (fun m1 I1 e1 => by
      have v0' := vmv (L' := L0.set 3 mE.next) (b' := 0) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e1 _ (by omega) (by omega))
      have v1' := vmv (L' := L0.set 3 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
        (e1 _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I1) (by rw [rdI I1]; exact h.size)
      exact ⟨ma, rvalue_binop' v1'.int (int_of_operand op) (le_eval (by omega) (by omega)), d⟩)
    (by split <;> rfl)
  generalize hL1 : L0.set 3 mE.next = L1 at R1 v31 I1
  have g1 : ∀ y, y ≠ 3 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := Val.sm (L' := L1) (b' := 0) (i' := 2) v0 (g1 0 (by decide)) (s1 _ (by omega) (by omega) v0.own)
  have v11 := Val.sm (L' := L1) (b' := 0) (i' := 2) v1 (g1 1 (by decide)) (s1 _ (by omega) (by omega) v1.own)
  have v21 := Val.sm (L' := L1) (b' := 0) (i' := 2) v2 (g1 2 (by decide)) (s1 _ (by omega) (by omega) v2.own)
  have st1 := step_branch' (P := P) (o := orc) (k := k) (more := []) (m := m1)
    (fr := F insertFn L1 0 2) (c := .copy (.var 3)) (yes := 2) (no := 1) rfl v31.int
  by_cases ile : i ≤ v.size
  case neg =>
    -- Past the size: the check traps.
    rw [ite_eq_right ile] at st1
    have st2 := step_trap' (P := P) (o := orc) (k := k) (more := []) (m := m1) (fr := F insertFn L1 1 0)
      (r := "telar check: index <= size_") rfl
    simp only [ite_true] at st1
    refine R0.fin (((R1.step st1).step st2).done (r := .trap) ⟨by simp, rfl⟩ ?_)
    exact ⟨⟨(TbcDs.Vec.insert_rep h.rep 16 true i y).2 (by rw [← h.rep.1]; omega), h.of_keepsAll I1.keeps.all fresh,
      I1.keeps.all⟩, fun _ _ _ he => by cases he⟩
  rw [ite_eq_left ile, ite_eq_right (by decide)] at st1
  -- `live 4`, `index == size_` into it.
  obtain ⟨m2, R2, v42, I2, n2, s2⟩ := ls (P := P) (o := orc) (k := k) (b := 2) (i := 0) (x := 4) (ty := bool)
    (v := .int (if i = v.size then 1 else 0)) I1 rfl (by rw [g1 4 (by decide)]; exact lL0 4 (by decide)) rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L1.set 4 m1.next) (b' := 2) (i' := 1) v01 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      have v1' := vmv (L' := L1.set 4 m1.next) (b' := 2) (i' := 1) v11 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I') (by rw [rdI I']; exact h.size)
      exact ⟨ma, rvalue_binop' v1'.int (int_of_operand op) (eq_eval (by omega) (by omega)), d⟩)
    (by split <;> rfl)
  generalize hL2 : L1.set 4 m1.next = L2 at R2 v42 I2
  have g2 : ∀ y, y ≠ 4 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v02 := Val.sm (L' := L2) (b' := 2) (i' := 2) v01 (g2 0 (by decide)) (s2 _ (by omega) (by omega) v01.own)
  have v12 := Val.sm (L' := L2) (b' := 2) (i' := 2) v11 (g2 1 (by decide)) (s2 _ (by omega) (by omega) v11.own)
  have v22 := Val.sm (L' := L2) (b' := 2) (i' := 2) v21 (g2 2 (by decide)) (s2 _ (by omega) (by omega) v21.own)
  have st3 := step_branch' (P := P) (o := orc) (k := k) (more := []) (m := m2)
    (fr := F insertFn L2 2 2) (c := .copy (.var 4)) (yes := 3) (no := 4) rfl v42.int
  have RB : Reach P orc (insertFn.call M [.ptr pb off 0, .int i, .int y] k) (St m1 k (F insertFn L1 2 0)) :=
    R0.trans (R1.step st1)
  by_cases ie : i = v.size
  case pos =>
    -- At the end: `emplace(std::move(value))`.
    rw [ite_eq_left ie, ite_eq_right (by decide)] at st3
    subst ie
    obtain ⟨m4, st5, sl5, I4, n4, e4, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := insertFn) (b := 3) (i := 0)
      (x := 5) (ty := .ptr) I2 rfl
      (by rw [g2 5 (by decide), g1 5 (by decide)]; exact lL0 5 (by decide)) rfl
    generalize hL4 : L2.set 5 m2.next = L4 at st5 sl5 I4
    have g4 : ∀ y, y ≠ 5 → L4[y]? = L2[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
    have v04 := vmv (L' := L4) (b' := 3) (i' := 1) v02 (g4 0 (by decide)) (e4 _ (by omega) (by omega))
    have v24 := vmv (L' := L4) (b' := 3) (i' := 1) v22 (g4 2 (by decide)) (e4 _ (by omega) (by omega))
    have ha : m4.operand (F insertFn L4 3 1) (.addr 2) = .ok (m4, .ptr (M.next + 2) 0 0) := by
      have hl : L4[2]? = some (M.next + 2) := by rw [g4 2 (by decide), g2 2 (by decide), g1 2 (by decide)]; exact lL0 2 (by decide)
      simp only [Mem.operand, hl]; rfl
    have ev : m4.operands (F insertFn L4 3 1) [.copy (.var 0), .addr 2] =
        .ok (m4, [.ptr pb off 0, .ptr (M.next + 2) 0 0]) := by
      simp only [Mem.operands, v04.operand, ha, Res.ok_bind, Res.pure_eq]
    have owns4 : ∀ b, Owns m4 pb off b ↔ Owns M pb off b := fun b => by unfold Owns; rw [rdI I4]
    have olt : ∀ b, Owns m4 pb off b → b < M.next := fun b o => (h.owns_ne ((owns4 b).1 o)).2.lt fresh
    have pre : EmplacePre pb off v l (.ptr (M.next + 2) 0 0) y m4 [.ptr pb off 0, .ptr (M.next + 2) 0 0] :=
      ⟨I4.fresh, rfl, h.of_keepsAll I4.keeps.all fresh, v24.read, ay, v24.own.root.canRead 0,
        fun qb qo qt e => by cases e; exact ⟨by omega, fun hb ow => by have := olt hb ow; omega⟩⟩
    obtain ⟨n5, r5, m5, ⟨hp5, granted⟩, ha5⟩ := call_rule_oracle (o := orc) (s := St m4 k (F insertFn L4 3 1))
      (dest := some (.var 5)) (emplaceV_oracle P fd.malloc fd.free fd.memcpy fd.a2 fd.a fd.r fd.l fd.f2 fd.d fd.c fd.g
        fd.b pb off v l (.ptr (M.next + 2) 0 0) y) rfl rfl rfl ev fd.e pre
    have R4 : Reach P orc (insertFn.call M [.ptr pb off 0, .int v.size, .int y] k) (St m4 k (F insertFn L4 3 1)) :=
      (RB.trans (R2.step st3)).step st5
    cases r5 with
    | trap => exact hp5.elim
    | unwind e =>
      obtain ⟨full', he, -, ka, fresh2, dead2, next2⟩ := hp5
      have hs := ha5.unwind_eq
      rw [unwindInto_out (fr := F insertFn L4 3 1) rfl] at hs
      have I5 : Inv [] (fun _ => False) M m5 L4 := I4.call (KeepsOut.of_all fun _ _ => ka _ _) dead2 fresh2 next2
      obtain ⟨kF, freshF, deadF, nextF⟩ := I5.release (fr := F insertFn L4 3 1) rfl
      exact (R4.trans ⟨n5, hs⟩).done (r := .unwind e) ⟨rfl, rfl⟩
        ⟨⟨Nat.le_refl _, full', he, h.of_keepsAll kF.all fresh, kF.all, freshF, deadF, nextF⟩, granted⟩
    | ret rv5 =>
    cases rv5 with
    | none => exact hp5.elim
    | some w =>
    obtain ⟨k2, hs2⟩ := ha5.ret_ex
    obtain ⟨v', hb, hpush, hv, ow, ownsOr, rfl, rq2, kr, freed, fresh2, aliveO, next2⟩ := hp5
    obtain ⟨m6, hw6, v56, o6, n6, f6, a6⟩ := (sl5.of_keepsOut kr (by omega) fun o => by have := olt _ o; omega).store
      (v := .ptr hb (4 * v.size) 0) rfl
    have stR : P.step orc { mem := m5, made := k2, stack := [F insertFn L4 3 1], status := .ret (some (.ptr hb (4 * v.size) 0)) } =
        St m6 k2 (F insertFn L4 3 2) := step_resume_some rfl hw6
    have stE := step_ret' (P := P) (o := orc) (k := k2) (more := []) (fr := F insertFn L4 3 2) rfl v56.next.operand
    have RF := (R4.trans ⟨n5, hs2⟩).step stR |>.step stE
    refine RF.done (r := .ret (some (.ptr hb (4 * v.size) 0))) ⟨rfl, rfl⟩ ⟨?_, fun _ _ _ he => by cases he⟩
    -- The frame's locals are below `m4.next`; what `emplace` left is outside them.
    have m2L : m2.next ∈ L4 := by
      have : L2.length = 26 := by rw [← hL2, ← hL1]; simp [L0]
      rw [← hL4]; exact List.mem_iff_getElem?.2 ⟨5, List.getElem?_set_self (by omega)⟩
    have locs : ∀ b ∈ L4, M.next ≤ b ∧ b < m4.next := fun b hb => ⟨I4.above b hb, I4.below b hb⟩
    have rel : ∀ b, (b < M.next ∨ m4.next ≤ b) → (m6.release (F insertFn L4 3 2)).blocks b = m5.blocks b := fun b hb =>
      (Mem.release_other _ _ fun hm => by have := locs b hm; omega).trans (o6 _ (by omega))
    have hbr : hb < M.next ∨ m4.next ≤ hb := ownsOr.imp (fun o => olt hb o.2.1) (·.2)
    have same : ∀ b, Owns m5 pb off b → b = hb := fun b o => by
      unfold Owns at o ow; rw [ow] at o; cases o; rfl
    have aliveF : ∀ b, M.next ≤ b → ((m6.release (F insertFn L4 3 2)).blocks b).alive = true → b = hb := fun b le alv => by
      by_cases hm : b ∈ L4
      · rw [Mem.release_local _ _ hm] at alv; cases alv
      · rw [Mem.release_other _ _ hm] at alv
        have ne2 : b ≠ m2.next := fun e => hm (e ▸ m2L)
        rw [o6 _ ne2] at alv
        by_cases lt1 : b < m4.next
        · exfalso
          cases hm1 : (m4.blocks b).alive with
          | true => exact hm (I4.conf b le hm1)
          | false => rw [kr.dead b lt1 hm1] at alv; cases alv
        · exact aliveO b (by omega) alv
    have deadF : ∀ _ : Owns m4 pb off hb, (m6.release (F insertFn L4 3 2)).DeadFrom M.next := fun o b le => by
      cases e : ((m6.release (F insertFn L4 3 2)).blocks b).alive
      · rfl
      · have := aliveF b le e; have := olt hb o; omega
    have eL : l.insertIdx v.size y = l ++ [y] := by rw [h.rep.1]; exact List.insertIdx_length_self
    have vF : VecAt (m6.release (F insertFn L4 3 2)) pb off v' (l.insertIdx v.size y) :=
      eL ▸ hv.of_eq (rel pb (Or.inl plt)) fun b o => (same b o) ▸ rel hb hbr
    have owF : Owns (m6.release (F insertFn L4 3 2)) pb off hb := by
      unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact ow
    refine ⟨v', hb, by rw [insert_end]; exact hpush, vF, owF,
      ownsOr.imp (fun r => ⟨r.1, (owns4 hb).1 r.2.1, deadF r.2.1⟩) fun r => ⟨r.1, by have := I4.next; omega⟩, rfl,
      VecAt.read_at vF owF (by rw [List.getElem?_insertIdx_self, ite_eq_left (by rw [h.rep.1]; exact Nat.le_refl _)]),
      ?_, ?_, fun hb' o ne => ?_, (f6 fresh2).release _, aliveF, ?_⟩
    · rw [read_of_block_eq (rel pb (Or.inl plt)), rq2, rdI I4]
    · refine (I4.keeps.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := Owns M pb off) (by simp) (by simp)).trans
        ((kr.mono I4.next).weaken (by simp) fun b o => (owns4 b).1 o) |>.trans (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
    · rw [rel hb' (Or.inl ((h.owns_ne o).2.lt fresh))]; exact freed hb' ((owns4 hb').2 o) ne
    · rw [Mem.release_next, n6]; have := I4.next; omega
  rw [ite_eq_right ie] at st3
  have il : i < v.size := by omega
  -- `live 6`, `size_ == capacity_` into it.
  obtain ⟨m3, R3, v63, I3, n3, s3⟩ := ls (P := P) (o := orc) (k := k) (b := 4) (i := 0) (x := 6) (ty := bool)
    (v := .int (if v.size = v.raw.cap then 1 else 0)) I2 rfl
    (by rw [g2 6 (by decide), g1 6 (by decide)]; exact lL0 6 (by decide)) rfl rfl
    (fun m' I' e' => by
      have v0' := vmv (L' := L2.set 6 m2.next) (b' := 4) (i' := 1) v02 (List.getElem?_set_ne (by decide))
        (e' _ (by omega) (by omega))
      obtain ⟨ma, op, d⟩ := opF v0' (rootI I') (by rw [rdI I']; exact h.size)
      obtain ⟨mb, op', d'⟩ := opF (v0'.of_block_eq (d.own _ v0'.own)) (rootI (inv_ld I' d)) (by rw [rdI (inv_ld I' d)]; exact h.cap)
      exact ⟨mb, rvalue_binop' (int_of_operand op) (int_of_operand op') (eq_eval (by omega) (by omega)), d.trans d'⟩)
    (by split <;> rfl)
  generalize hL3 : L2.set 6 m2.next = L3 at R3 v63 I3
  have g3 : ∀ y, y ≠ 6 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have st4 := step_branch' (P := P) (o := orc) (k := k) (more := []) (m := m3)
    (fr := F insertFn L3 4 2) (c := .copy (.var 6)) (yes := 5) (no := 6) rfl v63.int
  have RC : Reach P orc (insertFn.call M [.ptr pb off 0, .int i, .int y] k) (St m2 k (F insertFn L2 4 0)) :=
    RB.trans (R2.step st3)
  have lx : ∀ x, 7 ≤ x → x < 26 → L3[x]? = some (M.next + x) := fun x h1 h2 => by
    rw [g3 x (by omega), g2 x (by omega), g1 x (by omega)]; exact lL0 x h2
  have hm : M.next + 26 ≤ m3.next := by omega
  have sv : ∀ {x c ty w}, Val m2 (F insertFn L2 2 2) x c ty w → x ≠ 6 → c < m2.next → c ≠ M.next + 6 →
      ∀ b, Val m3 (F insertFn L3 b 0) x c ty w :=
    fun hv hx lt ne b => Val.sm hv (g3 _ hx) (s3 _ ne lt hv.own)
  by_cases full : v.size = v.raw.cap
  case pos =>
    rw [ite_eq_left full] at st4
    exact RC.fin ((R3.step st4).fin (full_path (vs0 := [.ptr pb off 0, .int i, .int y]) fd fresh h ay il full I3 hm
      (sv v02 (by decide) (by omega) (by omega) 5)
      (sv v12 (by decide) (by omega) (by omega) 5) (sv v22 (by decide) (by omega) (by omega) 5) lx))
  rw [ite_eq_right full] at st4
  simp only [ite_true] at st4
  refine RC.fin ((R3.step st4).fin (Fin.mono (room_path (vs0 := [.ptr pb off 0, .int i, .int y]) fd fresh h ay il (by omega) I3 hm
    (sv v02 (by decide) (by omega) (by omega) 6) (sv v12 (by decide) (by omega) (by omega) 6)
    (sv v22 (by decide) (by omega) (by omega) 6) lx) ?_))
  intro r m' p
  refine ⟨p, fun _ _ e he => ?_⟩
  subst he
  exact absurd p.2.1 (by omega)

theorem insert_correct (P : Program) (fd : Finds P) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat)
    (y : Int) : Triple P insertFn (InsertPre pb off v l i y) (InsertPost pb off v l i y) :=
  (insert_oracle P fd pb off v l i y).triple fun _ _ _ _ _ h => h.1

/-! ## Over the lowered program -/

theorem program_finds_insert : Finds program :=
  ⟨TbcHeap.Lowered.BoxInt.program_finds.1, TbcHeap.Lowered.BoxInt.program_finds.2.1, program_finds_vec.1,
    by decide +kernel, TbcHeap.Lowered.BoxInt.program_finds.2.2.1, program_finds_vec.2.1, program_finds_vec.2.2.1,
    program_finds_vec.2.2.2.1, TbcHeap.Lowered.BoxInt.program_finds.2.2.2.2.2.2.2.2.1, program_finds_vec.2.2.2.2.1,
    TbcHeap.Lowered.BoxInt.program_finds.2.2.2.2.1, program_finds_vec.2.2.2.2.2.1, program_finds_vec.2.2.2.2.2.2.1,
    program_finds_vec.2.2.2.2.2.2.2.1, by decide +kernel⟩

theorem insert_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) (y : Int) :
    Triple program insertFn (InsertPre pb off v l i y) (InsertPost pb off v l i y) :=
  insert_correct program program_finds_insert pb off v l i y

/-- Under an oracle that gives every allocation, `insert(index, value)` at an index within the size returns when
the grown count is within the maximum. -/
theorem insert_grants (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) (y : Int) {o : Oracle}
    (hg : Grants o) (hi : i ≤ v.size) (hc : TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount) {m : Mem}
    {vs : List Value} (k : Nat) (h : InsertPre pb off v l i y m vs) :
    ∃ n w, (program.run o n (insertFn.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := insert_oracle program program_finds_insert pb off v l i y o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ =>
    obtain ⟨v', he, -⟩ := (TbcDs.Vec.insert_rep h.2.2.1.rep 16 true i y).1 (by rw [← h.2.2.1.rep.1]; exact hi)
    have p1 : TbcDs.Vec.insert 16 true v i y = .trap := p.1
    rw [he] at p1; cases p1
  | .unwind x, _, _, gr => exact absurd rfl (gr hc hg x)

/-- `insert` never reaches undefined behavior, at any fuel. -/
theorem insert_not_ub {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} {i : Nat} {y : Int} {m : Mem}
    {vs : List Value} (h : InsertPre pb off v l i y m vs) (orc : Oracle) (k : Nat) :
    ∀ n, (program.run orc n (insertFn.call m vs k)).status ≠ .ub :=
  (insert_program pb off v l i y).no_ub orc k h

end TbcHeap.Lowered.VecInsert
