import TbcHeap.OptionRest

/-!
# The rest of the lowered `ds::Box<int, SystemAllocator>`

The members of `ds::Box<int, SystemAllocator>` (lib/base/ds/ds.cppm) that `BoxInt.lean` leaves, as
`TbcHeap/Lowered/DsInt.lean` holds their lowering, each a `Triple` against `TbcDs`'s model
(`TbcDs/OptionRest.lean` for `hasValue`, `moveNew`, `intoRaw` and `fromRaw`), composed through
`call_rule` from its callees' triples, and the same over `program` (`*_program`). The representation
is `BoxInt`'s `BoxAt`.

- `moveNew_correct`: `Box(Box&&)` takes `other`'s pointer through `std::exchange` and copies its
  allocator; `BoxM.moveNew` models both; only `this`'s 16 bytes and `other`'s `value_` change.
- `hasValue_correct`, `bool_correct`: `value_ != nullptr`, as `BoxM.hasValue`; they only load.
- `fromRaw_correct`: a `Box` of the allocation `intoRaw` handed out (`RawAt`), as `BoxM.fromRaw`; it
  calls the constructor `Box(Value*, Memory&)` and writes only the result's 16 bytes.
- `intoRaw_correct`: it hands out `value_`, the value's block alive and as it was, and leaves the
  `Box` null, as `BoxM.intoRaw`; only `value_`'s 8 bytes change.
- `get_correct`, `getMut_correct` (`get_core`, one body): the start of the heap block `value_`
  designates, which holds the value and is reached only through its root, so a caller of `getMut`
  writes through it; they only load, and trap exactly when `BoxM.get` does. `get_correct` restates
  `BoxInt.get_correct` with this postcondition, which names the block, as `operator*` needs.
- `deref_correct`, `arrow_correct` (`deref_core`): `operator*` and `operator->` call `get`, and keep
  its triple, through `OptionRest.fwd_core`.

None of them throws or allocates.
-/

namespace TbcHeap.Lowered.BoxRest

open TbcCore (Res Tag)
open TbcHeap.Lowered.DsInt
open TbcHeap.Flow
open TbcHeap.Lowered.BoxInt (BoxAt HeapInt GetPre Fits CtorPre CtorPost XchgPre XchgPost ptr_width)
open TbcHeap.Lowered.OptionRest (FwdPost fwd_core KeepsFrame rootW)
open TbcHeap.Lowered.OptionInt (bool_width)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-- A heap block of a `Box` is below the memory's next block. -/
theorem heap_lt {m : Mem} {hb : Nat} {y : Int} (h : HeapInt m hb y) (fresh : m.Fresh) : hb < m.next :=
  own_lt h.own fresh

/-- What a call from `m1` that only loaded, then a frame around it that returned, leave from `m`. -/
theorem loads_lift {m m1 m' mF : Mem} (h : Loads m1 m') (le : m.next ≤ m1.next)
    (low : ∀ c, c < m.next → m1.blocks c = m.blocks c) (top : ∀ c, c < m.next → mF.blocks c = m'.blocks c)
    (freshF : mF.Fresh) (nx : mF.next = m'.next) (dd : mF.DeadFrom m.next) : Loads m mF := by
  refine ⟨fun b off t ty lt => ?_, fun b off t lt c => ?_, fun b k lt r => ?_, fun b lt o => ?_, fun b lt d => ?_,
    fun b lt => ?_, freshF, by have := h.next; omega, dd⟩
  · rw [read_of_block_eq (top b lt), h.read b off t ty (by omega), read_of_block_eq (low b lt)]
  · exact canRead_of_block_eq (top b lt) (h.can b off t (by omega) (canRead_of_block_eq (low b lt) c))
  · exact Mem.Root.of_block_eq (top b lt) (h.root b k (by omega) (Mem.Root.of_block_eq (low b lt) r))
  · exact Mem.Own.of_block_eq (top b lt) (h.own b (by omega) (Mem.Own.of_block_eq (low b lt) o))
  · rw [top b lt]; exact h.dead b (by omega) (by rw [low b lt]; exact d)
  · rw [top b lt, h.kind b (by omega), low b lt]

theorem heap_of_eq {m m' : Mem} {hb : Nat} {y : Int} (h : HeapInt m hb y) (e : m'.blocks hb = m.blocks hb) :
    HeapInt m' hb y :=
  ⟨Mem.Own.of_block_eq e h.own, by rw [e]; exact h.heap, by rw [e]; exact h.size, by rw [read_of_block_eq e]; exact h.value⟩

/-! ## `hasValue()` and `operator bool()` -/

/-- It returns `value_ != nullptr`, as `BoxM.hasValue` gives it (`hasValue_rep`), and only loads; it
neither traps nor throws. -/
def FlagPost (bx : TbcDs.BoxM Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => v = some (.int (if bx.hasValue then 1 else 0)) ∧ Loads m m'
  | _, _ => False

/-- `value_ != nullptr`, through the root of `this`'s block: 1 exactly when the `Box` holds a value. -/
theorem cmp_eval {m m1 : Mem} {pb off n : Nat} {bx : TbcDs.BoxM Int} {x : Option Int} {w0 : Value}
    (h : BoxAt m (.ptr pb off 0) bx x) (fresh : m.Fresh) (root : m.Root pb n) (fits : off + 16 ≤ n)
    (rv0 : m.read (.ptr pb off 0) .ptr = some w0) (low : ∀ c, c < m.next → c ≠ pb → m1.blocks c = m.blocks c) :
    m1.ptrCmp .ne w0 .null = .ok (if bx.hasValue then 1 else 0) := by
  rw [TbcDs.BoxM.hasValue_rep h.rep]
  cases x with
  | none => rw [h.empty rfl] at rv0; cases rv0; rfl
  | some y =>
    obtain ⟨hb, rd, hi⟩ := h.value y rfl
    rw [rd] at rv0; cases rv0
    have ne : hb ≠ pb := TbcHeap.Lowered.BoxInt.HeapInt.ne_root hi root fits
    have al : (m1.blocks hb).alive = true := by rw [low _ (heap_lt hi fresh) ne]; exact hi.own.1
    simp [Mem.ptrCmp, ptrEq_ptr_null al]

theorem hasValue_correct (P : Program) (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P hasValueFn_2 (GetPre p bx x) (FlagPost bx) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨pb, off, n, hp', root, fits⟩ := h.root
  subst hp'
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : hasValueFn_2.accepts [.ptr pb off 0] = true := rfl
  let L := List.range' m.next 2
  let mE := (m.allocLocals hasValueFn_2.locals [.ptr pb off 0]).1
  have nE : mE.next = m.next + 2 := enter_next
  have v0 : Val mE (F hasValueFn_2 L 0 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE L := Inv.enter fresh
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := hasValueFn_2) I0 (b := 0)
    (i := 0) (x := 1) (b0 := m.next + 1) (ty := bool) rfl (by simp [L]) rfl
  let L1 := L.set 1 mE.next
  have low1 : ∀ c, c < m.next → m1.blocks c = m.blocks c := fun c lt =>
    (e1 c (by omega) (by omega)).trans (enter_low lt)
  have v01 : Val m1 (F hasValueFn_2 L1 0 1) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (by simp [L1, L]) (e1 _ (by omega) (by omega))
  obtain ⟨w0, rv0, -, -⟩ := h.value_read
  have rv1 : m1.read (.ptr pb (off + 0) 0) .ptr = some w0 := by
    rw [Nat.add_zero, read_of_block_eq (low1 pb plt)]; exact rv0
  have root1 : m1.Root pb n := Mem.Root.of_block_eq (low1 pb plt) root
  obtain ⟨m1', op1, hl1, -, -, -, o1'⟩ := operand_field v01.loc v01.own v01.read (root1.canRead off) rv1
  have cmp := cmp_eval (m1 := m1') h fresh root fits rv0 fun c lt ne => (o1' c ne).trans (low1 c lt)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (sl1.of_block_eq (o1' _ (by omega))).store
    (v := .int (if bx.hasValue then 1 else 0)) (by split <;> rfl)
  have st2 : P.step orc (St m1 k (F hasValueFn_2 L1 0 1)) = St m2 k (F hasValueFn_2 L1 0 2) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_ptrcmp' op1 operand_null cmp) hw2)
  have I2 : Inv [] (fun _ => False) m m2 L1 :=
    (I1.load hl1).local_ (fun c lt => o2 c (by omega)) (f2 (I1.load hl1).fresh) a2 (Nat.le_of_eq n2.symm)
  have st3 : P.step orc (St m2 k (F hasValueFn_2 L1 0 2)) =
      { mem := m2.release (F hasValueFn_2 L1 0 2), made := k, stack := [],
        status := .ret (some (.int (if bx.hasValue then 1 else 0))) } :=
    step_ret' rfl v12.next.operand
  have hrun : P.run orc 3 (hasValueFn_2.call m [.ptr pb off 0] k) =
      { mem := m2.release (F hasValueFn_2 L1 0 2), made := k, stack := [],
        status := .ret (some (.int (if bx.hasValue then 1 else 0))) } := by
    rw [enter_call k acc, run_three]
    exact (congrArg (P.step orc) ((congrArg (P.step orc) st1).trans st2)).trans st3
  refine ⟨3, .ret (some (.int (if bx.hasValue then 1 else 0))), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kp, frF, ddF, nxF⟩ := I2.release (fr := F hasValueFn_2 L1 0 2) rfl
  exact ⟨rfl, Loads.of_all kp.all frF nxF ddF⟩

/-- `GetPre` holds of a memory whose blocks below are those of `m`. -/
theorem getPre_of_low {m m1 : Mem} {p : Value} {bx : TbcDs.BoxM Int} {x : Option Int} (h : GetPre p bx x m [p])
    (fresh1 : m1.Fresh) (low : ∀ c, c < m.next → m1.blocks c = m.blocks c) : GetPre p bx x m1 [p] := by
  obtain ⟨fresh, -, hb⟩ := h
  obtain ⟨pb, off, n, rfl, root, -⟩ := hb.root
  refine ⟨fresh1, rfl, hb.of_block_eq fun c hc => low c ?_⟩
  rcases hc with ⟨pb', off', t', e, rfl⟩ | ⟨y, hb', hy, rd', rfl⟩
  · cases e; exact fresh.lt_of_canRead (root.canRead off)
  · obtain ⟨hb'', rd, hi⟩ := hb.value y hy
    rw [rd] at rd'; cases rd'
    exact heap_lt hi fresh

/-- `operator bool()`: `return hasValue();`. -/
theorem bool_correct (P : Program) (found : P.find hasValueFn_2.name = some hasValueFn_2) (p : Value)
    (bx : TbcDs.BoxM Int) (x : Option Int) : Triple P operator_boolFn_2 (GetPre p bx x) (FlagPost bx) := by
  refine tmono (fwd_core P operator_boolFn_2 hasValueFn_2 bool rfl rfl rfl found p (GetPre p bx x) (FlagPost bx)
    (hasValue_correct P p bx x) (fun m vs h => ⟨h.1, h.2.1, ?_⟩) (fun m m1 h f1 low => getPre_of_low h f1 low) ?_) ?_
  · obtain ⟨_, _, _, rfl, _, _⟩ := h.2.2.root; rfl
  · intro m m1 r m' h le hq
    cases r with
    | ret v =>
      obtain ⟨rfl, ld⟩ := hq
      exact ⟨fun _ e => (by cases e), ld.fresh, fun _ e => (by cases e; exact ⟨_, rfl, by split <;> rfl, ld.gone⟩),
        fun c _ lt => KeepsFrame.of_loads ld lt⟩
    | trap => exact hq.elim
    | unwind e => exact hq.elim
  · intro m vs r mF _ ⟨m1, m', le, low, hq, top, freshF, nx, dd⟩
    cases r with
    | ret v =>
      obtain ⟨rfl, ld⟩ := hq
      exact ⟨rfl, loads_lift ld le low top freshF nx (dd ⟨_, rfl⟩)⟩
    | trap => exact hq.elim
    | unwind e => exact hq.elim

/-! ## `get()`, `getMut()`, `operator*` and `operator->` -/

/-- On a return, `BoxM.get` gives `y`, and the result is the start of the heap block `value_` designates,
which holds `y` and is reached only through its root, so that a caller writes through it; the call only
loads. On a trap, `BoxM.get` traps, and the call only loaded. It never throws. -/
def GetPost (p : Value) (bx : TbcDs.BoxM Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => ∃ y hb, bx.get = .ok y ∧ v = some (.ptr hb 0 0) ∧ m.read p .ptr = some (.ptr hb 0 0) ∧
      HeapInt m' hb y ∧ Loads m m'
  | .trap, m' => bx.get = .trap ∧ KeepsAll m.next m m' ∧ m'.Fresh
  | .unwind _, _ => False

/-- `get` and `getMut`, which lower to one body: `TELAR_CHECK(value_ != nullptr); return *value_;`. -/
theorem get_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr, .val bool, .val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = getFn_2.blocks) (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P f (GetPre p bx x) (GetPost p bx) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨pb, off, n, hp', root, fits⟩ := h.root
  subst hp'
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : f.accepts [.ptr pb off 0] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let L := List.range' m.next f.locals.length
  let mE := (m.allocLocals f.locals [.ptr pb off 0]).1
  have nE : mE.next = m.next + 3 := by rw [enter_next, hl]; rfl
  have v0 : Val mE (F f L 0 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param (i := 0) (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE L := Inv.enter fresh
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := f) I0 (b := 0)
    (i := 0) (x := 1) (b0 := m.next + 1) (ty := bool) (by simp [hb, getFn_2]) (by simp [L, hl]) (by simp [hl])
  let L1 := L.set 1 mE.next
  have low1 : ∀ c, c < m.next → m1.blocks c = m.blocks c := fun c lt =>
    (e1 c (by omega) (by omega)).trans (enter_low lt)
  have v01 : Val m1 (F f L1 0 1) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (by simp [L1, L, hl]) (e1 _ (by omega) (by omega))
  obtain ⟨w0, rv0, vnone, vsome⟩ := h.value_read
  have rv1 : m1.read (.ptr pb (off + 0) 0) .ptr = some w0 := by
    rw [Nat.add_zero, read_of_block_eq (low1 pb plt)]; exact rv0
  have root1 : m1.Root pb n := Mem.Root.of_block_eq (low1 pb plt) root
  obtain ⟨m1', op1, hl1, r1', n1', -, o1'⟩ := operand_field v01.loc v01.own v01.read (root1.canRead off) rv1
  have low1' : ∀ c, c < m.next → c ≠ pb → m1'.blocks c = m.blocks c := fun c lt ne => (o1' c ne).trans (low1 c lt)
  have cmp := cmp_eval (m1 := m1') h fresh root fits rv0 low1'
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (sl1.of_block_eq (o1' _ (by omega))).store
    (v := .int (if bx.hasValue then 1 else 0)) (by split <;> rfl)
  have st2 : P.step orc (St m1 k (F f L1 0 1)) = St m2 k (F f L1 0 2) :=
    step_stmt (by simp [hb, getFn_2]) (by simp) (exec_assign (rvalue_ptrcmp' op1 operand_null cmp) hw2)
  have I2 : Inv [] (fun _ => False) m m2 L1 :=
    (I1.load hl1).local_ (fun c lt => o2 c (by omega)) (f2 (I1.load hl1).fresh) a2 (Nat.le_of_eq n2.symm)
  have st3 : P.step orc (St m2 k (F f L1 0 2)) =
      St m2 k (F f L1 (if (if bx.hasValue then (1 : Int) else 0) = 0 then 1 else 2) 0) :=
    step_branch' (by simp [hb, getFn_2]) v12.next.int
  have hrun : ∀ j, P.run orc (3 + j) (f.call m [.ptr pb off 0] k) =
      P.run orc j (St m2 k (F f L1 (if (if bx.hasValue then (1 : Int) else 0) = 0 then 1 else 2) 0)) := by
    intro j; rw [run_add, enter_call k acc, run_three]
    exact congrArg (P.run orc j) ((congrArg (P.step orc) ((congrArg (P.step orc) st1).trans st2)).trans st3)
  have hv := TbcDs.BoxM.hasValue_rep h.rep
  cases x with
  | none =>
    have e : bx.hasValue = false := hv
    rw [e] at hrun
    have hT : P.run orc 4 (f.call m [.ptr pb off 0] k) = { St m2 k (F f L1 1 0) with status := .trap } := by
      rw [show 4 = 3 + 1 from rfl, hrun, run_one]
      exact step_trap' (r := "telar check: value_ != nullptr") (by simp [hb, getFn_2])
    refine ⟨4, .trap, by rw [hT]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hT]
    exact ⟨(TbcDs.BoxM.get_rep h.rep).2 rfl, I2.keeps.all, I2.fresh⟩
  | some y =>
    have e : bx.hasValue = true := hv
    rw [e] at hrun
    obtain ⟨hb', rfl, hi⟩ := vsome y rfl
    have ne : hb' ≠ pb := TbcHeap.Lowered.BoxInt.HeapInt.ne_root hi root fits
    have hlt := heap_lt hi fresh
    -- `live 2`, `value_` into it, returned.
    obtain ⟨m3, st4, sl3, I3, n3, e3, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := f) I2 (b := 2)
      (i := 0) (x := 2) (b0 := m.next + 2) (ty := .ptr) (by simp [hb, getFn_2]) (by simp [L1, L, hl]) (by simp [hl])
    let L2 := L1.set 2 m2.next
    have nx2 : m2.next = m.next + 4 := by rw [n2, n1', n1, nE]
    have v03 : Val m3 (F f L2 2 1) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      vmv v01 (by simp [L2, L1, L, hl]) ((e3 _ (by omega) (by omega)).trans ((o2 _ (by omega)).trans (o1' _ (by omega))))
    have pb3 : m3.blocks pb = m1'.blocks pb := (e3 _ (by omega) (by omega)).trans (o2 _ (by omega))
    have rv3 : m3.read (.ptr pb (off + 0) 0) .ptr = some (.ptr hb' 0 0) := by
      rw [read_of_block_eq pb3, r1']; exact rv1
    obtain ⟨m3', op3, hl3, -, n3', -, o3'⟩ := operand_field v03.loc v03.own v03.read
      ((Mem.Root.of_block_eq pb3 (I1.keeps.root pb n plt id root |> fun r => load_keeps_root hl1 r)).canRead off) rv3
    obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ := (sl3.of_block_eq (o3' _ (by omega))).store (v := .ptr hb' 0 0) rfl
    have st5 : P.step orc (St m3 k (F f L2 2 1)) = St m4 k (F f L2 2 2) :=
      step_stmt (by simp [hb, getFn_2]) (by simp) (exec_assign (rvalue_use op3) hw4)
    have I4 : Inv [] (fun _ => False) m m4 L2 :=
      (I3.load hl3).local_ (fun c lt => o4 c (by omega)) (f4 (I3.load hl3).fresh) a4 (Nat.le_of_eq n4.symm)
    have st6 : P.step orc (St m4 k (F f L2 2 2)) =
        { mem := m4.release (F f L2 2 2), made := k, stack := [], status := .ret (some (.ptr hb' 0 0)) } :=
      step_ret' (by simp [hb, getFn_2]) v24.next.operand
    have hR : P.run orc 6 (f.call m [.ptr pb off 0] k) =
        { mem := m4.release (F f L2 2 2), made := k, stack := [], status := .ret (some (.ptr hb' 0 0)) } := by
      rw [show 6 = 3 + 3 from rfl, hrun, run_three]
      exact (congrArg (P.step orc) ((congrArg (P.step orc) st4).trans st5)).trans st6
    refine ⟨6, .ret (some (.ptr hb' 0 0)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kp, frF, ddF, nxF⟩ := I4.release (fr := F f L2 2 2) rfl
    have eF : (m4.release (F f L2 2 2)).blocks hb' = m.blocks hb' := by
      rw [release_low I4.above hlt, o4 _ (by omega), o3' _ ne, e3 _ (by omega) (by omega), o2 _ (by omega), low1' _ hlt ne]
    exact ⟨y, hb', (TbcDs.BoxM.get_rep h.rep).1 y rfl, rfl, rv0, heap_of_eq hi eF, Loads.of_all kp.all frF nxF ddF⟩

theorem get_correct (P : Program) (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P getFn_2 (GetPre p bx x) (GetPost p bx) :=
  get_core P getFn_2 rfl rfl rfl p bx x

theorem getMut_correct (P : Program) (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P getMutFn_2 (GetPre p bx x) (GetPost p bx) :=
  get_core P getMutFn_2 rfl rfl rfl p bx x

/-- What a call from `m1` that kept every block below its frame, then a frame around it, leave from `m`. -/
theorem keepsAll_lift {m m1 m' mF : Mem} (h : KeepsAll m1.next m1 m') (le : m.next ≤ m1.next)
    (low : ∀ c, c < m.next → m1.blocks c = m.blocks c) (top : ∀ c, c < m.next → mF.blocks c = m'.blocks c) :
    KeepsAll m.next m mF :=
  ((KeepsAll.of_blocks low).trans (h.mono le)).trans (KeepsAll.of_blocks top)

/-- `operator*` and `operator->` of `Box<int>`, one body: `return get();` (`&get()`), as `get`'s triple says. -/
theorem deref_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr, .val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = operator_Fn_4.blocks) (found : P.find getFn_2.name = some getFn_2) (p : Value)
    (bx : TbcDs.BoxM Int) (x : Option Int) : Triple P f (GetPre p bx x) (GetPost p bx) := by
  refine tmono (fwd_core P f getFn_2 .ptr hl hp (by rw [hb]; rfl) found p (GetPre p bx x) (GetPost p bx)
    (get_correct P p bx x) (fun m vs h => ⟨h.1, h.2.1, ?_⟩) (fun m m1 h f1 low => getPre_of_low h f1 low) ?_) ?_
  · obtain ⟨_, _, _, rfl, _, _⟩ := h.2.2.root; rfl
  · intro m m1 r m' h le hq
    cases r with
    | ret v =>
      obtain ⟨y, hb', -, rfl, -, -, ld⟩ := hq
      exact ⟨fun _ e => (by cases e), ld.fresh, fun _ e => (by cases e; exact ⟨_, rfl, rfl, ld.gone⟩),
        fun c _ lt => KeepsFrame.of_loads ld lt⟩
    | trap =>
      obtain ⟨-, ka, fr'⟩ := hq
      exact ⟨fun _ e => (by cases e), fr', fun _ e => (by cases e), fun c _ lt => ⟨(ka .null 0).dead c lt,
        fun o => ⟨(ka .null 0).own c lt o, ((ka .null 0).root c _ lt o.root).2.1⟩⟩⟩
    | unwind e => exact hq.elim
  · intro m vs r mF h ⟨m1, m', le, low, hq, top, freshF, nx, dd⟩
    obtain ⟨fresh, rfl, hp'⟩ := h
    obtain ⟨pb, off, n, rfl, root, -⟩ := hp'.root
    have plt := fresh.lt_of_canRead (root.canRead off)
    cases r with
    | ret v =>
      obtain ⟨y, hb', hg, rfl, rd, hi, ld⟩ := hq
      rw [read_of_block_eq (low pb plt)] at rd
      have hlt : hb' < m.next := by
        cases x with
        | none => rw [hp'.empty rfl] at rd; cases rd
        | some y' =>
          obtain ⟨hb'', rd', hi'⟩ := hp'.value y' rfl
          rw [rd'] at rd; cases rd
          exact heap_lt hi' fresh
      exact ⟨y, hb', hg, rfl, rd, heap_of_eq hi (top hb' hlt), loads_lift ld le low top freshF nx (dd ⟨_, rfl⟩)⟩
    | trap =>
      obtain ⟨hg, ka, -⟩ := hq
      exact ⟨hg, keepsAll_lift ka le low top, freshF⟩
    | unwind e => exact hq.elim

theorem deref_correct (P : Program) (found : P.find getFn_2.name = some getFn_2) (p : Value) (bx : TbcDs.BoxM Int)
    (x : Option Int) : Triple P operator_Fn_4 (GetPre p bx x) (GetPost p bx) :=
  deref_core P operator_Fn_4 rfl rfl rfl found p bx x

theorem arrow_correct (P : Program) (found : P.find getFn_2.name = some getFn_2) (p : Value) (bx : TbcDs.BoxM Int)
    (x : Option Int) : Triple P operator_Fn_5 (GetPre p bx x) (GetPost p bx) :=
  deref_core P operator_Fn_5 rfl rfl rfl found p bx x

/-! ## `fromRaw(value, memory)` -/

/-- `v` is what `intoRaw` hands out of a `Box` holding `x`: null when `x` is none, else the start of a
heap block holding the value. -/
def RawAt (m : Mem) (v : Value) (x : Option Int) : Prop :=
  (x = none ∧ v = .null) ∨ ∃ y hb, x = some y ∧ v = .ptr hb 0 0 ∧ HeapInt m hb y

/-- What `fromRaw` needs: a fresh memory; the result's place, the root of a block of the caller with 16
bytes there; the value, null or a heap block holding an `int`, as `intoRaw` hands it out; and any
allocator pointer. -/
def FromRawPre (r v q : Value) (x : Option Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, v, q] ∧ (∃ rb roff n, r = .ptr rb roff 0 ∧ m.Root rb n ∧ roff + 16 ≤ n) ∧ RawAt m v x ∧
    MemTy.ptr.admits q = true

/-- It returns, the result a `Box` modeled by what `BoxM.fromRaw` gives of the allocation, holding `x`,
its `value_` the pointer it was given and its `memory_` the allocator; it writes only the result's 16
bytes. It neither traps nor throws. -/
def FromRawPost (r v q : Value) (x : Option Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => BoxAt m' r (TbcDs.BoxM.fromRaw (x.map some)) x ∧ m'.read r .ptr = some v ∧
      m'.read (r.shift 8) .ptr = some q ∧ Writes m m' r 16
  | _, _ => False

theorem fromRaw_correct (P : Program) (found : P.find BoxFn_3.name = some BoxFn_3) (r v q : Value) (x : Option Int) :
    Triple P fromRawFn (FromRawPre r v q x) (FromRawPost r v q x) := by
  intro orc m vs k ⟨fresh, hvs, ⟨rb, roff, n, hr, root, fits⟩, raw, aq⟩
  subst hvs hr
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead roff)
  have av : MemTy.ptr.admits v = true := by
    rcases raw with ⟨-, rfl⟩ | ⟨_, _, -, rfl, -⟩ <;> rfl
  have acc : fromRawFn.accepts [.ptr rb roff 0, v, q] = true := by
    simp only [Func.accepts, fromRawFn]; simp [av, aq]; rfl
  let L := List.range' m.next 3
  let mE := (m.allocLocals fromRawFn.locals [.ptr rb roff 0, v, q]).1
  have nE : mE.next = m.next + 3 := enter_next
  have v0 : Val mE (F fromRawFn L 0 0) 0 (m.next + 0) .ptr (.ptr rb roff 0) := enter_param rfl rfl
  have v1 : Val mE (F fromRawFn L 0 0) 1 (m.next + 1) .ptr v := enter_param rfl rfl av
  have v2 : Val mE (F fromRawFn L 0 0) 2 (m.next + 2) .ptr q := enter_param rfl rfl aq
  let rs : List (Value × Nat) := [(.ptr rb roff 0, 16)]
  have I0 : Inv rs (fun _ => False) m mE L := Inv.enter fresh
  have rootE : mE.Root rb n := Mem.Root.of_block_eq (enter_low rlt) root
  have hs : (F fromRawFn L 0 0).stmt? = some (.call none BoxFn_3.name [.copy (.var 0), .copy (.var 1), .copy (.var 2)]) := rfl
  obtain ⟨n1, r1, m1, hq, ha⟩ := call_rule (o := orc) (s := St mE k (F fromRawFn L 0 0)) (m1 := mE)
    (TbcHeap.Lowered.BoxInt.ctor_correct P (.ptr rb roff 0) v q) rfl rfl hs
    (operands_cons v0.operand (operands_cons v1.operand (operands_cons v2.operand operands_nil))) found
    ⟨I0.fresh, rfl, rootW rootE roff, fun _ _ _ e => by cases e; rw [rootE.2.1]; exact fits, av, aq⟩
  cases r1 with
  | trap => exact hq.elim
  | unwind e => exact hq.elim
  | ret rv =>
  cases rv with
  | some _ => exact hq.elim
  | none =>
  obtain ⟨rv0, rq8, wr⟩ := hq
  obtain ⟨k1, e1⟩ := ha.ret_ex
  have I1 : Inv rs (fun _ => False) m m1 L :=
    I0.call (KeepsOut.of_keeps wr.keeps ⟨16, by simp [rs], Nat.le_refl _⟩) wr.dead wr.fresh wr.next
  have st2 : P.step orc { mem := m1, made := k1, stack := [F fromRawFn L 0 0], status := .ret none } =
      St m1 k1 (F fromRawFn L 0 1) := step_resume hs
  have st3 : P.step orc (St m1 k1 (F fromRawFn L 0 1)) =
      { mem := m1.release (F fromRawFn L 0 1), made := k1, stack := [], status := .ret none } := step_ret_none' rfl
  have hR : Reach P orc (fromRawFn.call m [.ptr rb roff 0, v, q] k)
      { mem := m1.release (F fromRawFn L 0 1), made := k1, stack := [], status := .ret none } :=
    ((Reach.trans ⟨0, by rw [enter_call k acc]; rfl⟩ ⟨n1, e1⟩).step st2).step st3
  refine Fin.mono (hR.done (r := .ret none) ⟨rfl, rfl⟩ ?_) fun _ _ q => q
  obtain ⟨kp, frF, ddF, nxF⟩ := I1.release (fr := F fromRawFn L 0 1) rfl
  have relF : ∀ c, c < m.next → (m1.release (F fromRawFn L 0 1)).blocks c = m1.blocks c := fun c lt =>
    release_low I1.above lt
  have kF := kp.single
  have rootF : (m1.release (F fromRawFn L 0 1)).Root rb n := kF.root rb n rlt root
  have rdF : (m1.release (F fromRawFn L 0 1)).read (.ptr rb roff 0) .ptr = some v := by
    rw [read_of_block_eq (relF rb rlt)]; exact rv0
  have rqF : (m1.release (F fromRawFn L 0 1)).read ((Value.ptr rb roff 0).shift 8) .ptr = some q := by
    rw [Value.shift, read_of_block_eq (relF rb rlt)]; exact rq8
  refine ⟨⟨TbcDs.BoxM.fromRaw_rep x, ⟨rb, roff, n, rfl, rootF, fits⟩, ⟨q, rqF, aq⟩, fun y hy => ?_, fun hx => ?_⟩,
    rdF, rqF, ⟨kF, rootW rootF roff, frF, nxF, ddF⟩⟩
  · rcases raw with ⟨e, -⟩ | ⟨y', hb, e, rfl, hi⟩
    · rw [e] at hy; cases hy
    · rw [e] at hy; cases hy
      exact ⟨hb, rdF, hi.of_keeps kF (heap_lt hi fresh)
        (fun _ _ _ e' => by cases e'; exact TbcHeap.Lowered.BoxInt.HeapInt.ne_root hi root fits)⟩
  · rcases raw with ⟨-, rfl⟩ | ⟨y', hb, e, -, -⟩
    · exact rdF
    · rw [e] at hx; cases hx

/-! ## `intoRaw()` -/

/-- It returns `value_`, as it was, which `RawAt` describes, the value's block alive and as it was;
`BoxM.intoRaw` gives the `Box`'s model, null; only `value_`'s 8 bytes changed. It neither traps nor
throws. -/
def IntoRawPost (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => ∃ b' a, bx.intoRaw = .ok (b', a) ∧ a = x.map some ∧ BoxAt m' p b' none ∧
      m.read p .ptr = some v ∧ RawAt m' v x ∧ Writes m m' p 8
  | _, _ => False

theorem intoRaw_correct (P : Program) (found : P.find exchangeFn.name = some exchangeFn)
    (found' : P.find __exchangeFn.name = some __exchangeFn) (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P intoRawFn (GetPre p bx x) (IntoRawPost p bx x) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨pb, off, n, hp', root, fits⟩ := h.root
  subst hp'
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : intoRawFn.accepts [.ptr pb off 0] = true := rfl
  let L := List.range' m.next 4
  let mE := (m.allocLocals intoRawFn.locals [.ptr pb off 0]).1
  have nE : mE.next = m.next + 4 := enter_next
  have v0 : Val mE (F intoRawFn L 0 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  let rs : List (Value × Nat) := [(.ptr pb off 0, 8)]
  have I0 : Inv rs (fun _ => False) m mE L := Inv.enter fresh
  -- `live 1`, `&value_` into it.
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := intoRawFn) I0 (b := 0)
    (i := 0) (x := 1) (b0 := m.next + 1) (ty := .ptr) rfl (by simp [L]) rfl
  let L1 := L.set 1 mE.next
  have low1 : ∀ c, c < m.next → m1.blocks c = m.blocks c := fun c lt =>
    (e1 c (by omega) (by omega)).trans (enter_low lt)
  have v01 : Val m1 (F intoRawFn L1 0 1) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (by simp [L1, L]) (e1 _ (by omega) (by omega))
  have offL : m1.offset (.ptr pb off 0) ((0 : Nat) : Int) 1 = .ok (.ptr pb off 0) := by
    simpa using offset_in (m := m1) (t := 0) 0 (Mem.Root.of_block_eq (low1 pb plt) root).1
      (by rw [low1 pb plt, root.2.1]; omega)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := sl1.store (v := .ptr pb off 0) rfl
  have st2 : P.step orc (St m1 k (F intoRawFn L1 0 1)) = St m2 k (F intoRawFn L1 0 2) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_offset v01.loc v01.own v01.read offL) hw2)
  have I2 : Inv rs (fun _ => False) m m2 L1 :=
    I1.local_ (fun c lt => o2 c (by omega)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm)
  -- `live 2`, `nullptr` into it.
  obtain ⟨m3, st3, sl3, I3, n3, e3, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := intoRawFn) I2 (b := 0)
    (i := 2) (x := 2) (b0 := m.next + 2) (ty := .ptr) rfl (by simp [L1, L]) rfl
  let L2 := L1.set 2 m2.next
  obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ := sl3.store (v := .null) rfl
  have st4 : P.step orc (St m3 k (F intoRawFn L2 0 3)) = St m4 k (F intoRawFn L2 0 4) :=
    step_stmt rfl (by simp) (exec_assign rfl hw4)
  have I4 : Inv rs (fun _ => False) m m4 L2 :=
    I3.local_ (fun c lt => o4 c (by omega)) (f4 I3.fresh) a4 (Nat.le_of_eq n4.symm)
  -- `live 3`, `std::exchange(value_, nullptr)` into it.
  obtain ⟨m5, st5, sl5, I5, n5, e5, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := intoRawFn) I4 (b := 0)
    (i := 4) (x := 3) (b0 := m.next + 3) (ty := .ptr) rfl (by simp [L2, L1, L]) rfl
  let L3 := L2.set 3 m4.next
  have nx2 : m2.next = m.next + 5 := by rw [n2, n1, nE]
  have nx4 : m4.next = m.next + 6 := by rw [n4, n3, nx2]
  have v15 : Val m5 (F intoRawFn L3 0 5) 1 mE.next .ptr (.ptr pb off 0) :=
    vmv v12 (by simp [L3, L2, L1, L]) ((e5 _ (by omega) (by omega)).trans ((o4 _ (by omega)).trans
      (e3 _ (by omega) (by omega))))
  have low5 : ∀ c, c < m.next → m5.blocks c = m.blocks c := fun c lt => by
    rw [e5 c (by omega) (by omega), o4 c (by omega), e3 c (by omega) (by omega), o2 c (by omega), low1 c lt]
  obtain ⟨w0, rv0, vnone, vsome⟩ := h.value_read
  have aw : MemTy.ptr.admits w0 = true := by
    cases x with
    | none => rw [vnone rfl]; rfl
    | some y => obtain ⟨hb, e, -⟩ := vsome y rfl; rw [e]; rfl
  have hs5 : (F intoRawFn L3 0 5).stmt? = some (.call (some (.var 3)) exchangeFn.name [.copy (.var 1), .addr 2]) := rfl
  have ev5 : m5.operands (F intoRawFn L3 0 5) [.copy (.var 1), .addr 2] = .ok (m5, [.ptr pb off 0, .ptr m2.next 0 0]) :=
    operands_cons v15.operand (operands_cons (by simp [Mem.operand, L3, L2, L1, L]; rfl) operands_nil)
  obtain ⟨n6, r6, m6, hq6, ha6⟩ := call_rule (o := orc) (s := St m5 k (F intoRawFn L3 0 5)) (m1 := m5)
    (TbcHeap.Lowered.BoxInt.exchange_correct P found' (.ptr pb off 0) w0 (.ptr m2.next 0 0)) rfl rfl hs5 ev5 found
    ⟨I5.fresh, rfl, ⟨pb, off, n, rfl, Mem.Root.of_block_eq (low5 pb plt) root, by omega⟩,
      by rw [read_of_block_eq (low5 pb plt)]; exact rv0, aw, rfl⟩
  cases r6 with
  | trap => exact hq6.elim
  | unwind e => exact hq6.elim
  | ret rv =>
  obtain ⟨rfl, rn6, wr6⟩ := hq6
  obtain ⟨k6, e6⟩ := ha6.ret_ex
  have I6 : Inv rs (fun _ => False) m m6 L3 :=
    I5.call (KeepsOut.of_keeps wr6.keeps ⟨8, by simp [rs], Nat.le_refl _⟩) wr6.dead wr6.fresh wr6.next
  obtain ⟨m7, hw7, v37, o7, n7, f7, a7⟩ := (sl5.of_keeps wr6.keeps (by omega)).store aw
  have st6 : P.step orc { mem := m6, made := k6, stack := [F intoRawFn L3 0 5], status := .ret (some w0) } =
      St m7 k6 (F intoRawFn L3 0 6) := step_resume_some hs5 hw7
  have I7 : Inv rs (fun _ => False) m m7 L3 :=
    I6.local_ (fun c lt => o7 c (by omega)) (f7 I6.fresh) a7 (Nat.le_of_eq n7.symm)
  have st7 : P.step orc (St m7 k6 (F intoRawFn L3 0 6)) =
      { mem := m7.release (F intoRawFn L3 0 6), made := k6, stack := [], status := .ret (some w0) } :=
    step_ret' rfl v37.next.operand
  have hR : Reach P orc (intoRawFn.call m [.ptr pb off 0] k)
      { mem := m7.release (F intoRawFn L3 0 6), made := k6, stack := [], status := .ret (some w0) } :=
    ((((((Reach.trans ⟨0, by rw [enter_call k acc]; rfl⟩ (Reach.one st1)).step st2).step st3).step st4).step st5).trans
      ⟨n6, e6⟩ |>.step st6).step st7
  refine Fin.mono (hR.done (r := .ret (some w0)) ⟨rfl, rfl⟩ ?_) fun _ _ q => q
  obtain ⟨kp, frF, ddF, nxF⟩ := I7.release (fr := F intoRawFn L3 0 6) rfl
  have kF := kp.single
  have relF : (m7.release (F intoRawFn L3 0 6)).blocks pb = m6.blocks pb := by
    rw [release_low I7.above plt, o7 _ (by omega)]
  have rootF := kF.root pb n plt root
  obtain ⟨b', a, hi, hb', ea⟩ := TbcDs.BoxM.intoRaw_rep h.rep
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨b', a, hi, ea, ⟨hb', ⟨pb, off, n, rfl, rootF, fits⟩, ⟨q, ?_, aq⟩, fun _ e => (by cases e),
    fun _ => (by rw [read_of_block_eq relF]; exact rn6)⟩, rv0, ?_, ⟨kF, rootW rootF off, frF, nxF, ddF⟩⟩
  · rw [Value.shift] at rq ⊢
    rw [kF.read _ _ _ _ plt (fun _ _ _ e => by cases e; exact Or.inr (Or.inr (by omega)))]; exact rq
  · cases x with
    | none => exact Or.inl ⟨rfl, vnone rfl⟩
    | some y =>
      obtain ⟨hb, rfl, hi'⟩ := vsome y rfl
      exact Or.inr ⟨y, hb, rfl, rfl, hi'.of_keeps kF (heap_lt hi' fresh)
        (fun _ _ _ e' => by cases e'; exact TbcHeap.Lowered.BoxInt.HeapInt.ne_root hi' root fits)⟩

/-! ## The move constructor `Box(Box&&)` -/

/-- A heap block that a frame kept, apart from its objects, holds its `int` still. -/
theorem heap_of_keepsOut {N : Nat} {m m' : Mem} {hb : Nat} {y : Int} {rs : List (Value × Nat)} {own : Nat → Prop}
    (h : HeapInt m hb y) (k : KeepsOut N m m' rs own) (lt : hb < N) (no : ¬own hb) (ap : ∀ r ∈ rs, Apart r.1 hb) :
    HeapInt m' hb y := by
  have root := k.root hb 4 lt no (by rw [← h.size]; exact h.own.root)
  exact ⟨k.owned hb lt no h.own, by rw [k.kind hb lt]; exact h.heap, root.2.1,
    by rw [k.read _ _ _ _ lt no (fun r hr _ _ _ e => Or.inl (ap r hr _ _ _ e))]; exact h.value⟩

/-- Two objects of 16 bytes that do not overlap. -/
def Apart16 (p o : Value) : Prop :=
  ∀ pb poff pt ob ooff ot, p = .ptr pb poff pt → o = .ptr ob ooff ot → pb ≠ ob ∨ poff + 16 ≤ ooff ∨ ooff + 16 ≤ poff

/-- What the move constructor needs: a fresh memory; `this`, the root of a block of the caller with 16
bytes there, which the constructor brings to life; and `other` designating a `Box` whose model is `bo`,
holding `xo`, apart from `this`, as two live objects are. -/
def MoveNewPre (p o : Value) (bo : TbcDs.BoxM Int) (xo : Option Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p, o] ∧ BoxAt m o bo xo ∧ (∃ pb poff n, p = .ptr pb poff 0 ∧ m.Root pb n ∧ poff + 16 ≤ n) ∧
    Apart16 p o

/-- It returns; `BoxM.moveNew` gives both models: `this` holds `other`'s value, its `value_` and
`memory_` what `other`'s were, and `other` is null, its allocator as it was; below the call only
`this`'s 16 bytes and `other`'s `value_` changed. It neither traps nor throws. -/
def MoveNewPost (p o : Value) (bo : TbcDs.BoxM Int) (xo : Option Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ b' o', bo.moveNew = .ok (b', o') ∧ BoxAt m' p b' xo ∧ BoxAt m' o o' none ∧
      m'.read p .ptr = m.read o .ptr ∧ m'.read (p.shift 8) .ptr = m.read (o.shift 8) .ptr ∧
      KeepsOut m.next m m' [(p, 16), (o, 8)] (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem moveNew_correct (P : Program) (found : P.find exchangeFn.name = some exchangeFn)
    (found' : P.find __exchangeFn.name = some __exchangeFn) (p o : Value) (bo : TbcDs.BoxM Int) (xo : Option Int) :
    Triple P BoxFn_2 (MoveNewPre p o bo xo) (MoveNewPost p o bo xo) := by
  intro orc m vs k ⟨fresh, hvs, ho, ⟨pb, poff, n, hp, root, fits⟩, sep⟩
  subst hvs hp
  obtain ⟨ob, ooff, on, hoo, rooto, fitso⟩ := ho.root
  subst hoo
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead poff)
  have olt : ob < m.next := fresh.lt_of_canRead (rooto.canRead ooff)
  have sp := sep pb poff 0 ob ooff 0 rfl rfl
  have acc : BoxFn_2.accepts [.ptr pb poff 0, .ptr ob ooff 0] = true := rfl
  let L := List.range' m.next 5
  let mE := (m.allocLocals BoxFn_2.locals [.ptr pb poff 0, .ptr ob ooff 0]).1
  have nE : mE.next = m.next + 5 := enter_next
  have v0 : Val mE (F BoxFn_2 L 0 0) 0 (m.next + 0) .ptr (.ptr pb poff 0) := enter_param rfl rfl
  have v1 : Val mE (F BoxFn_2 L 0 0) 1 (m.next + 1) .ptr (.ptr ob ooff 0) := enter_param rfl rfl
  let rs : List (Value × Nat) := [(.ptr pb poff 0, 16), (.ptr ob ooff 0, 8)]
  have I0 : Inv rs (fun _ => False) m mE L := Inv.enter fresh
  -- `live 2`, `&other.value_` into it.
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := BoxFn_2) I0 (b := 0)
    (i := 0) (x := 2) (b0 := m.next + 2) (ty := .ptr) rfl (by simp [L]) rfl
  let L1 := L.set 2 mE.next
  have v11 : Val m1 (F BoxFn_2 L1 0 1) 1 (m.next + 1) .ptr (.ptr ob ooff 0) :=
    vmv v1 (by simp [L1, L]) (e1 _ (by omega) (by omega))
  have offL : m1.offset (.ptr ob ooff 0) ((0 : Nat) : Int) 1 = .ok (.ptr ob ooff 0) := by
    have r1 := Mem.Root.of_block_eq ((e1 ob (by omega) (by omega)).trans (enter_low olt)) rooto
    simpa using offset_in (m := m1) (t := 0) 0 r1.1 (by rw [r1.2.1]; omega)
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := sl1.store (v := .ptr ob ooff 0) rfl
  have st2 : P.step orc (St m1 k (F BoxFn_2 L1 0 1)) = St m2 k (F BoxFn_2 L1 0 2) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_offset v11.loc v11.own v11.read offL) hw2)
  have I2 : Inv rs (fun _ => False) m m2 L1 :=
    I1.local_ (fun c lt => o2 c (by omega)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm)
  -- `live 3`, `nullptr` into it.
  obtain ⟨m3, st3, sl3, I3, n3, e3, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := BoxFn_2) I2 (b := 0)
    (i := 2) (x := 3) (b0 := m.next + 3) (ty := .ptr) rfl (by simp [L1, L]) rfl
  let L2 := L1.set 3 m2.next
  obtain ⟨m4, hw4, -, o4, n4, f4, a4⟩ := sl3.store (v := .null) rfl
  have st4 : P.step orc (St m3 k (F BoxFn_2 L2 0 3)) = St m4 k (F BoxFn_2 L2 0 4) :=
    step_stmt rfl (by simp) (exec_assign rfl hw4)
  have I4 : Inv rs (fun _ => False) m m4 L2 :=
    I3.local_ (fun c lt => o4 c (by omega)) (f4 I3.fresh) a4 (Nat.le_of_eq n4.symm)
  -- `live 4`, `std::exchange(other.value_, nullptr)` into it.
  obtain ⟨m5, st5, sl5, I5, n5, e5, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := BoxFn_2) I4 (b := 0)
    (i := 4) (x := 4) (b0 := m.next + 4) (ty := .ptr) rfl (by simp [L2, L1, L]) rfl
  let L3 := L2.set 4 m4.next
  have nx2 : m2.next = m.next + 6 := by rw [n2, n1, nE]
  have nx4 : m4.next = m.next + 7 := by rw [n4, n3, nx2]
  have low5 : ∀ c, c < m.next → m5.blocks c = m.blocks c := fun c lt => by
    rw [e5 c (by omega) (by omega), o4 c (by omega), e3 c (by omega) (by omega), o2 c (by omega),
      e1 c (by omega) (by omega), enter_low lt]
  have v25 : Val m5 (F BoxFn_2 L3 0 5) 2 mE.next .ptr (.ptr ob ooff 0) :=
    vmv v22 (by simp [L3, L2, L1, L]) ((e5 _ (by omega) (by omega)).trans ((o4 _ (by omega)).trans
      (e3 _ (by omega) (by omega))))
  obtain ⟨w0, rv0, vnone, vsome⟩ := ho.value_read
  have aw : MemTy.ptr.admits w0 = true := by
    cases xo with
    | none => rw [vnone rfl]; rfl
    | some y => obtain ⟨hb, e, -⟩ := vsome y rfl; rw [e]; rfl
  have hs5 : (F BoxFn_2 L3 0 5).stmt? = some (.call (some (.var 4)) exchangeFn.name [.copy (.var 2), .addr 3]) := rfl
  have ev5 : m5.operands (F BoxFn_2 L3 0 5) [.copy (.var 2), .addr 3] = .ok (m5, [.ptr ob ooff 0, .ptr m2.next 0 0]) :=
    operands_cons v25.operand (operands_cons (by simp [Mem.operand, L3, L2, L1, L]; rfl) operands_nil)
  obtain ⟨n6, r6, m6, hq6, ha6⟩ := call_rule (o := orc) (s := St m5 k (F BoxFn_2 L3 0 5)) (m1 := m5)
    (TbcHeap.Lowered.BoxInt.exchange_correct P found' (.ptr ob ooff 0) w0 (.ptr m2.next 0 0)) rfl rfl hs5 ev5 found
    ⟨I5.fresh, rfl, ⟨ob, ooff, on, rfl, Mem.Root.of_block_eq (low5 ob olt) rooto, by omega⟩,
      by rw [read_of_block_eq (low5 ob olt)]; exact rv0, aw, rfl⟩
  cases r6 with
  | trap => exact hq6.elim
  | unwind e => exact hq6.elim
  | ret rv =>
  obtain ⟨rfl, rn6, wr6⟩ := hq6
  obtain ⟨k6, e6⟩ := ha6.ret_ex
  have I6 : Inv rs (fun _ => False) m m6 L3 :=
    I5.call (KeepsOut.of_keeps wr6.keeps ⟨8, by simp [rs], Nat.le_refl _⟩) wr6.dead wr6.fresh wr6.next
  obtain ⟨m7, hw7, v47, o7, n7, f7, a7⟩ := (sl5.of_keeps wr6.keeps (by omega)).store aw
  have st6 : P.step orc { mem := m6, made := k6, stack := [F BoxFn_2 L3 0 5], status := .ret (some w0) } =
      St m7 k6 (F BoxFn_2 L3 0 6) := step_resume_some hs5 hw7
  have I7 : Inv rs (fun _ => False) m m7 L3 :=
    I6.local_ (fun c lt => o7 c (by omega)) (f7 I6.fresh) a7 (Nat.le_of_eq n7.symm)
  -- `value_ = taken`.
  have v07 : Val m7 (F BoxFn_2 L3 0 6) 0 (m.next + 0) .ptr (.ptr pb poff 0) := by
    have v05 : Val m5 (F BoxFn_2 L3 0 5) 0 (m.next + 0) .ptr (.ptr pb poff 0) :=
      vmv v0 (by simp [L3, L2, L1, L]) (by
        rw [e5 _ (by omega) (by omega), o4 _ (by omega), e3 _ (by omega) (by omega), o2 _ (by omega),
          e1 _ (by omega) (by omega)])
    exact vmv (v05.of_keeps wr6.keeps (by omega) (fun _ _ _ e => by cases e; omega)) rfl (o7 _ (by omega))
  obtain ⟨m8, hwr8, hs8, rd8, root8, nx8, ot8⟩ := field_store (k := 0) (ty := .ptr) (v := w0) v07
    (I7.keeps.root pb n plt id root) (by rw [ptr_width]; omega) aw
  have st7 : P.step orc (St m7 k6 (F BoxFn_2 L3 0 6)) = St m8 k6 (F BoxFn_2 L3 0 7) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v47.next.operand) hwr8)
  have I8 : Inv rs (fun _ => False) m m8 L3 := I7.store hs8 (p := .ptr pb poff 0) (n := 16) (by simp [rs])
    (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [ptr_width]; omega⟩) ⟨_, _, _, rfl⟩
  -- `dead 3`.
  obtain ⟨st8, I9⟩ := step_dead (P := P) (o := orc) (k := k6) (fn := BoxFn_2) (b := 0) (i := 7) (x := 3)
    (b0 := m2.next) I8 rfl (by simp [L3, L2, L1, L])
  let m9 := m8.endBlock m2.next
  -- `memory_ = other.memory_`.
  obtain ⟨q0, rq0, aq0⟩ := ho.memory
  have rq9 : m9.read (.ptr ob (ooff + 8) 0) .ptr = some q0 := by
    rw [I9.keeps.read _ _ _ _ olt id (fun r hr => by
      simp only [rs, List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl
      · intro _ _ _ e; cases e; simp only [ptr_width]; omega
      · intro _ _ _ e; cases e; exact Or.inr (Or.inr (by omega)))]
    exact rq0
  have v19 : Val m9 (F BoxFn_2 L3 0 8) 1 (m.next + 1) .ptr (.ptr ob ooff 0) := by
    have v15 : Val m5 (F BoxFn_2 L3 0 5) 1 (m.next + 1) .ptr (.ptr ob ooff 0) :=
      vmv v11 (by simp [L3, L2, L1, L]) (by
        rw [e5 _ (by omega) (by omega), o4 _ (by omega), e3 _ (by omega) (by omega), o2 _ (by omega)])
    have v17 := vmv (v15.of_keeps wr6.keeps (by omega) (fun _ _ _ e => by cases e; omega)) (b' := 0) (i' := 6)
      (L' := L3) rfl (o7 _ (by omega))
    exact vmv v17 rfl ((Mem.endBlock_other _ (by omega)).trans (ot8 _ (by omega)))
  have rooto9 : m9.Root ob on := I9.keeps.root ob on olt id rooto
  obtain ⟨m9', op9, hl9, r9', n9', -, o9'⟩ := operand_field v19.loc v19.own v19.read (rooto9.canRead ooff) rq9
  have v09 : Val m9' (F BoxFn_2 L3 0 8) 0 (m.next + 0) .ptr (.ptr pb poff 0) := by
    exact vmv v07 rfl (((o9' _ (by omega)).trans (Mem.endBlock_other _ (by omega))).trans (ot8 _ (by omega)))
  have root9 : m9'.Root pb n := load_keeps_root hl9 (I9.keeps.root pb n plt id root)
  obtain ⟨m10, hwr10, hs10, rd10, root10, nx10, ot10⟩ := field_store (k := 8) (ty := .ptr) (v := q0) v09 root9
    (by rw [ptr_width]; omega) aq0
  have st9 : P.step orc (St m9 k6 (F BoxFn_2 L3 0 8)) = St m10 k6 (F BoxFn_2 L3 0 9) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use op9) hwr10)
  have I10 : Inv rs (fun _ => False) m m10 L3 := (I9.load hl9).store hs10 (p := .ptr pb poff 0) (n := 16) (by simp [rs])
    (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [ptr_width]; omega⟩) ⟨_, _, _, rfl⟩
  have st10 : P.step orc (St m10 k6 (F BoxFn_2 L3 0 9)) =
      { mem := m10.release (F BoxFn_2 L3 0 9), made := k6, stack := [], status := .ret none } := step_ret_none' rfl
  have hR : Reach P orc (BoxFn_2.call m [.ptr pb poff 0, .ptr ob ooff 0] k)
      { mem := m10.release (F BoxFn_2 L3 0 9), made := k6, stack := [], status := .ret none } := by
    have R0 : Reach P orc (BoxFn_2.call m [.ptr pb poff 0, .ptr ob ooff 0] k) (St mE k (F BoxFn_2 L 0 0)) :=
      ⟨0, by rw [enter_call k acc]; rfl⟩
    have R5 := ((((R0.step st1).step st2).step st3).step st4).step st5
    exact ((((((R5.trans ⟨n6, e6⟩).step st6).step st7).step st8).step st9).step st10)
  refine Fin.mono (hR.done (r := .ret none) ⟨rfl, rfl⟩ ?_) fun _ _ q => q
  obtain ⟨kp, frF, ddF, nxF⟩ := I10.release (fr := F BoxFn_2 L3 0 9) rfl
  have relF : ∀ c, c < m.next → (m10.release (F BoxFn_2 L3 0 9)).blocks c = m10.blocks c := fun c lt =>
    release_low I10.above lt
  have rootF := kp.root pb n plt id root
  have rootoF := kp.root ob on olt id rooto
  -- Stores into `this`'s 16 bytes leave `other`'s `value_`.
  have dj : ∀ k : Nat, k ≤ 8 → ∀ b off t off' t', Value.ptr pb (poff + k) 0 = .ptr b off t → Value.ptr ob ooff 0 = .ptr b off' t' →
      off' + MemTy.ptr.width ≤ off ∨ off + MemTy.ptr.width ≤ off' := by
    intro k hk _ _ _ _ _ e e'
    cases e; cases e'
    rcases sp with h | h | h
    · exact absurd rfl h
    · right; rw [ptr_width]; omega
    · left; rw [ptr_width]; omega
  have rp0 : (m10.release (F BoxFn_2 L3 0 9)).read (.ptr pb poff 0) .ptr = some w0 := by
    rw [read_of_block_eq (relF pb plt), read_store_disjoint hs10 (fun _ _ _ _ _ e e' => by
      cases e; cases e'; exact Or.inl (by rw [ptr_width]; omega)), r9', read_of_block_eq (Mem.endBlock_other _ (by omega))]
    simpa using rd8
  have rp8 : (m10.release (F BoxFn_2 L3 0 9)).read (.ptr pb (poff + 8) 0) .ptr = some q0 := by
    rw [read_of_block_eq (relF pb plt)]; exact rd10
  have ro0 : (m10.release (F BoxFn_2 L3 0 9)).read (.ptr ob ooff 0) .ptr = some .null := by
    rw [read_of_block_eq (relF ob olt), read_store_disjoint hs10 (dj 8 (Nat.le_refl _)), r9',
      read_of_block_eq (Mem.endBlock_other _ (by omega)), read_store_disjoint hs8 (dj 0 (by omega)),
      read_of_block_eq (o7 _ (by omega))]
    exact rn6
  have ro8 : (m10.release (F BoxFn_2 L3 0 9)).read (.ptr ob (ooff + 8) 0) .ptr = some q0 := by
    rw [kp.read _ _ _ _ olt id (fun r hr => by
      simp only [rs, List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl
      · intro _ _ _ e; cases e; simp only [ptr_width]; omega
      · intro _ _ _ e; cases e; exact Or.inr (Or.inr (by omega)))]
    exact rq0
  refine ⟨_, _, rfl, ⟨ho.rep, ⟨pb, poff, n, rfl, rootF, fits⟩, ⟨q0, rp8, aq0⟩, fun y hy => ?_, fun hx => ?_⟩,
    ⟨rfl, ⟨ob, ooff, on, rfl, rootoF, fitso⟩, ⟨q0, ro8, aq0⟩, fun _ e => (by cases e), fun _ => ro0⟩,
    rp0.trans rv0.symm, rp8.trans rq0.symm, kp, frF, ddF, nxF⟩
  · obtain ⟨hb, rfl, hi⟩ := vsome y hy
    refine ⟨hb, rp0, heap_of_keepsOut hi kp (heap_lt hi fresh) id fun r hr => ?_⟩
    simp only [rs, List.mem_cons, List.mem_nil_iff, or_false] at hr
    rcases hr with rfl | rfl
    · intro _ _ _ e; cases e; exact TbcHeap.Lowered.BoxInt.HeapInt.ne_root hi root fits
    · intro _ _ _ e; cases e; exact TbcHeap.Lowered.BoxInt.HeapInt.ne_root hi rooto fitso
  · rw [← vnone hx]; exact rp0

/-! ## The lowered unit as a program -/

/-- The functions of the lowered unit find one another by name: the hypotheses of the theorems above
hold of `program`. -/
theorem program_finds :
    program.find hasValueFn_2.name = some hasValueFn_2 ∧ program.find getFn_2.name = some getFn_2 ∧
      program.find BoxFn_3.name = some BoxFn_3 ∧ program.find exchangeFn.name = some exchangeFn ∧
      program.find __exchangeFn.name = some __exchangeFn := by
  decide +kernel

theorem moveNew_program (p o : Value) (bo : TbcDs.BoxM Int) (xo : Option Int) :
    Triple program BoxFn_2 (MoveNewPre p o bo xo) (MoveNewPost p o bo xo) :=
  moveNew_correct program program_finds.2.2.2.1 program_finds.2.2.2.2 p o bo xo

theorem hasValue_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program hasValueFn_2 (GetPre p bx x) (FlagPost bx) := hasValue_correct program p bx x

theorem bool_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program operator_boolFn_2 (GetPre p bx x) (FlagPost bx) := bool_correct program program_finds.1 p bx x

theorem fromRaw_program (r v q : Value) (x : Option Int) :
    Triple program fromRawFn (FromRawPre r v q x) (FromRawPost r v q x) :=
  fromRaw_correct program program_finds.2.2.1 r v q x

theorem intoRaw_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program intoRawFn (GetPre p bx x) (IntoRawPost p bx x) :=
  intoRaw_correct program program_finds.2.2.2.1 program_finds.2.2.2.2 p bx x

theorem get_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program getFn_2 (GetPre p bx x) (GetPost p bx) := get_correct program p bx x

theorem getMut_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program getMutFn_2 (GetPre p bx x) (GetPost p bx) := getMut_correct program p bx x

theorem deref_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program operator_Fn_4 (GetPre p bx x) (GetPost p bx) := deref_correct program program_finds.2.1 p bx x

theorem arrow_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program operator_Fn_5 (GetPre p bx x) (GetPost p bx) := arrow_correct program program_finds.2.1 p bx x

end TbcHeap.Lowered.BoxRest
