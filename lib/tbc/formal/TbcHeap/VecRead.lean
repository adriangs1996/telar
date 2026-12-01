import TbcHeap.VecPush
import TbcHeap.Flow
import TbcHeap.StringSpec
import TbcHeap.MapLeaf
import TbcDs.VecRest

/-!
# The readers of `Vec<int>`

`size()`, `capacity()`, `empty()`, `data()`, `dataMut()`, `begin()`, `end()`, `memory()`, `front()`,
`frontMut()`, `back()`, `view()` and `viewMut()` of `ds::Vec<int, SystemAllocator>`, as
`TbcHeap/Lowered/DsInt.lean` holds them, against `TbcDs.Vec`: each returns what the model reads, and only
loads, so the `Vec` is as it was. `view()` and `viewMut()` construct a `std::span` through `ds::spanOver` and
libc++'s hardened constructor, whose triples for `int` this file proves too.
-/

namespace TbcHeap.Lowered.VecRead

open TbcCore (Res Tag)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.VecInt
open TbcHeap.Lowered.BoxInt (u64 ptr_width Fits Mem.Root.canWrite)
open TbcHeap.Lowered.StringInt (SpanCtorPre SpanCtorPost IdPre IdPost)
open TbcHeap.Flow (wrap64)
open TbcHeap.Lowered.MapInt (leaf_id_core leaf_toAddr_core leaf_spanCtor_core leaf_spanOver_core)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-- Arithmetic on block numbers, through the `next` of the memories `live` makes. -/
local macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

/-- What a reader returns, `Q` of the memory it started from: the call only loads, and the `Vec` is as it
was. It neither traps nor throws. -/
def ReadPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (Q : Mem → Value → Prop) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some r), m' => Q m r ∧ VecAt m' pb off v l ∧ Loads m m'
  | _, _ => False

/-! ## Fields -/

/-- A reader that returns one of the `Vec`'s fields, `*(this + k)`. -/
theorem field_core (P : Program) (f : Func) (k : Nat) (ty : MemTy) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = [{ stmts := [], term := .ret (some (.copy (.«at» 0 k ty))), unwind := none }])
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (Q : Mem → Value → Prop)
    (hQ : ∀ m, VecAt m pb off v l → ∃ w, m.read (.ptr pb (off + k) 0) ty = some w ∧ Q m w) :
    Triple P f (VecPre pb off v l) (ReadPost pb off v l Q) := by
  intro orc m vs kk ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨w, rw0, qw⟩ := hQ m h
  have acc : f.accepts [.ptr pb off 0] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let mE := (m.allocLocals f.locals [.ptr pb off 0]).1
  let fr := entry f m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  obtain ⟨m1, op1, hl1, -, -, -, -⟩ := operand_field v0.loc v0.own v0.read
    ((Mem.Root.of_block_eq (enter_low plt) root).canRead off) (by rw [read_of_block_eq (enter_low plt)]; exact rw0)
  have hrun : P.run orc 1 (f.call m [.ptr pb off 0] kk) =
      { mem := m1.release fr, made := kk, stack := [], status := .ret (some w) } := by
    rw [enter_call kk acc, run_one]
    exact step_ret' (by simp [hb]) op1
  refine ⟨1, .ret (some w), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := (I0.load hl1).release (fr := fr) rfl
  exact ⟨qw, h.of_keepsAll kF.all fresh, Loads.of_all kF.all freshF nextF deadF⟩

/-- `size()` returns the model's size, the length of the list. -/
def SizePost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) : Mem → List Value → Outcome → Mem → Prop :=
  ReadPost pb off v l fun _ r => r = .int v.size

/-- `capacity()` returns the model's capacity. -/
def CapacityPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) : Mem → List Value → Outcome → Mem → Prop :=
  ReadPost pb off v l fun _ r => r = .int v.raw.cap

/-- `data()`, `dataMut()` and `begin()` return `items_`: null when there is no storage, else the start of
the storage block the `Vec` owns. -/
def DataPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) : Mem → List Value → Outcome → Mem → Prop :=
  ReadPost pb off v l fun m r => m.read (.ptr pb (off + 8) 0) .ptr = some r ∧
    ((r = .null ∧ v.raw.cap = 0) ∨ ∃ hb, r = .ptr hb 0 0 ∧ Owns m pb off hb)

theorem size_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P sizeFn (VecPre pb off v l) (SizePost pb off v l) :=
  field_core P sizeFn 16 u64 rfl rfl rfl pb off v l _ fun _ h => ⟨_, h.size, rfl⟩

theorem capacity_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P capacityFn (VecPre pb off v l) (CapacityPost pb off v l) :=
  field_core P capacityFn 24 u64 rfl rfl rfl pb off v l _ fun _ h => ⟨_, h.cap, rfl⟩

theorem items_read {m : Mem} {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} (h : VecAt m pb off v l) :
    ∃ w, m.read (.ptr pb (off + 8) 0) .ptr = some w ∧ m.read (.ptr pb (off + 8) 0) .ptr = some w ∧
      ((w = .null ∧ v.raw.cap = 0) ∨ ∃ hb, w = .ptr hb 0 0 ∧ Owns m pb off hb) := by
  obtain ⟨it, ri, hi⟩ := h.items
  refine ⟨it, ri, ri, ?_⟩
  rcases hi with ⟨e, c⟩ | ⟨hb, e, -, -⟩
  · exact Or.inl ⟨e, c⟩
  · subst e; exact Or.inr ⟨hb, rfl, ri⟩

theorem data_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P dataFn (VecPre pb off v l) (DataPost pb off v l) :=
  field_core P dataFn 8 .ptr rfl rfl rfl pb off v l _ fun _ h => items_read h

theorem dataMut_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P dataMutFn (VecPre pb off v l) (DataPost pb off v l) :=
  field_core P dataMutFn 8 .ptr rfl rfl rfl pb off v l _ fun _ h => items_read h

theorem begin_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P beginFn (VecPre pb off v l) (DataPost pb off v l) :=
  field_core P beginFn 8 .ptr rfl rfl rfl pb off v l _ fun _ h => items_read h

/-- `memory()` returns `memory_`, the allocator the `Vec` was given. -/
def MemoryPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) : Mem → List Value → Outcome → Mem → Prop :=
  ReadPost pb off v l fun m r => m.read (.ptr pb off 0) .ptr = some r

theorem memory_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P memoryFn (VecPre pb off v l) (MemoryPost pb off v l) := by
  intro orc m vs kk ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨q, rq, adq⟩ := h.memory
  have acc : memoryFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, memoryFn, MemTy.admits]
  let mE := (m.allocLocals memoryFn.locals [.ptr pb off 0]).1
  let fr := entry memoryFn m
  have nextE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, memoryFn]
  have step1 := step_live (P := P) (o := orc) (k := kk) (more := []) (fr := fr) (m := mE) (ty := .ptr)
    (by simp [fr, memoryFn]) h1 (by simp [fr, memoryFn])
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have s11 : Slot m1 fr1 1 mE.next .ptr := live_slot h1 (by simp [fr, memoryFn])
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  obtain ⟨m1a, op1, hl1, -, -, -, -⟩ := operand_field (k := 0) v01.loc v01.own v01.read
    ((I1.keeps.root pb n plt id root).canRead off) (by rw [Nat.add_zero, I1.keeps.read pb _ 0 .ptr plt id (by simp)]; exact rq)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (s11.of_load hl1).store adq
  have step2 : P.step orc { mem := m1, made := kk, stack := [fr1], status := .running } =
      { mem := m2, made := kk, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, memoryFn]) (by simp) (exec_assign (rvalue_use op1) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    (I1.load hl1).local_ (fun b lt => o2 b (by nx)) (f2 (I1.load hl1).fresh) a2 (by nx)
  have step3 : P.step orc { mem := m2, made := kk, stack := [fr1.next], status := .running } =
      { mem := m2.release fr1.next, made := kk, stack := [], status := .ret (some q) } :=
    step_ret' (by simp [fr1, fr, memoryFn]) v12.next.operand
  have hrun : P.run orc 3 (memoryFn.call m [.ptr pb off 0] kk) =
      { mem := m2.release fr1.next, made := kk, stack := [], status := .ret (some q) } := by
    rw [enter_call kk acc, run_three, step1, step2, step3]
  refine ⟨3, .ret (some q), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := fr1.next) rfl
  exact ⟨rq, h.of_keepsAll kF.all fresh, Loads.of_all kF.all freshF nextF deadF⟩

/-- `empty()` returns whether the model's size is 0, the list empty. -/
def EmptyPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) : Mem → List Value → Outcome → Mem → Prop :=
  ReadPost pb off v l fun _ r => r = .int (if v.size = 0 then 1 else 0)

theorem empty_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P emptyFn (VecPre pb off v l) (EmptyPost pb off v l) := by
  intro orc m vs kk ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : emptyFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, emptyFn, MemTy.admits]
  let mE := (m.allocLocals emptyFn.locals [.ptr pb off 0]).1
  let fr := entry emptyFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, `0` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, emptyFn]
  have step1 := step_live (P := P) (o := orc) (k := kk) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, emptyFn]) h1 (by simp [fr, emptyFn])
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» u64.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (live_slot h1 (by simp [fr, emptyFn]) : Slot m1 fr1 1 mE.next u64).store
    (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := kk, stack := [fr1], status := .running } =
      { mem := m2, made := kk, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, emptyFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b lt => o2 b (by nx)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm)
  -- `live 2`, `size_ == 0` into it.
  let fr2 := fr1.next
  have h2 : fr2.locals[2]? = some (m.next + 2) := by simp [fr2, fr1, fr, emptyFn]
  have step3 := step_live (P := P) (o := orc) (k := kk) (more := []) (fr := fr2) (m := m2) (ty := bool)
    (by simp [fr2, fr1, fr, emptyFn]) h2 (by simp [fr2, fr1, fr, emptyFn])
  let m3 := (m2.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h2 _
  have v03 : Val m3 fr3 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (v01.of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)
  have v13 : Val m3 fr3 1 mE.next u64 (.int 0) := v12.next.live (by decide) (by nx) (by nx)
  obtain ⟨m3a, op3, hl3, -, -, -, -⟩ := operand_field v03.loc v03.own v03.read
    ((I3.keeps.root pb n plt id root).canRead off) (by rw [I3.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size)
  obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ := ((live_slot h2 (by simp [fr2, fr1, fr, emptyFn]) :
    Slot m3 fr3 2 m2.next bool).of_load hl3).store (v := .int (if v.size = 0 then 1 else 0)) (by split <;> rfl)
  have step4 : P.step orc { mem := m3, made := kk, stack := [fr3], status := .running } =
      { mem := m4, made := kk, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, emptyFn]) (by simp)
      (exec_assign (rvalue_binop' (op := .eq) (ty := ⟨64, false⟩) (int_of_operand op3) (v13.of_load hl3).int
        (eq_eval (a := v.size) (b := 0) (by omega) (by omega))) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    (I3.load hl3).local_ (fun b lt => o4 b (by nx)) (f4 (I3.load hl3).fresh) a4 (by nx)
  have step5 : P.step orc { mem := m4, made := kk, stack := [fr3.next], status := .running } =
      { mem := m4.release fr3.next, made := kk, stack := [], status := .ret (some (.int (if v.size = 0 then 1 else 0))) } :=
    step_ret' (by simp [fr3, fr2, fr1, fr, emptyFn]) v24.next.operand
  have hrun : P.run orc (2 + 3) (emptyFn.call m [.ptr pb off 0] kk) =
      { mem := m4.release fr3.next, made := kk, stack := [], status := .ret (some (.int (if v.size = 0 then 1 else 0))) } := by
    rw [enter_call kk acc, run_add, run_two, step1, step2, run_three, step3, step4, step5]
  refine ⟨_, .ret (some _), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := fr3.next) rfl
  exact ⟨rfl, h.of_keepsAll kF.all fresh, Loads.of_all kF.all freshF nextF deadF⟩

/-- `end()` returns one past the last value, `items_ + size_`: null when there is no storage. -/
def EndPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) : Mem → List Value → Outcome → Mem → Prop :=
  ReadPost pb off v l fun m r => ∃ it, m.read (.ptr pb (off + 8) 0) .ptr = some it ∧ r = it.shift (4 * v.size)

theorem end_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P endFn (VecPre pb off v l) (EndPost pb off v l) := by
  intro orc m vs kk ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨it, ri, hi⟩ := h.items
  have acc : endFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, endFn, MemTy.admits]
  let mE := (m.allocLocals endFn.locals [.ptr pb off 0]).1
  let fr := entry endFn m
  have nextE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, endFn]
  have step1 := step_live (P := P) (o := orc) (k := kk) (more := []) (fr := fr) (m := mE) (ty := .ptr)
    (by simp [fr, endFn]) h1 (by simp [fr, endFn])
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have s11 : Slot m1 fr1 1 mE.next .ptr := live_slot h1 (by simp [fr, endFn])
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  have root1 := I1.keeps.root pb n plt id root
  obtain ⟨m1a, opA, hlA, -, -, -, -⟩ := operand_field v01.loc v01.own v01.read (root1.canRead off)
    (by rw [I1.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ri)
  have v01a := v01.of_load hlA
  obtain ⟨m1b, opB, hlB, -, -, -, -⟩ := operand_field v01a.loc v01a.own v01a.read
    ((load_keeps_root hlA root1).canRead off)
    (by rw [(I1.load hlA).keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size)
  have I1b := (I1.load hlA).load hlB
  have offE : m1b.offset it ((v.size : Nat) : Int) 4 = .ok (it.shift (4 * v.size)) := by
    rcases hi with ⟨rfl, c0⟩ | ⟨hb, rfl, -, ha⟩
    · have : v.size = 0 := by omega
      rw [this]; rfl
    · have ha' := ha.of_keepsOut I1b.keeps (ha.lt fresh) id (by simp)
      rw [offset_scaled _ _ ha'.own.1 (by rw [ha'.size]; omega)]
      simp only [Value.shift]; congr 2; omega
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := ((s11.of_load hlA).of_load hlB).store (v := it.shift (4 * v.size))
    (by rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, -⟩ <;> rfl)
  have step2 : P.step orc { mem := m1, made := kk, stack := [fr1], status := .running } =
      { mem := m2, made := kk, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, endFn]) (by simp) (exec_assign (rvalue_offset' opA (int_of_operand opB) offE) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals := I1b.local_ (fun b lt => o2 b (by nx)) (f2 I1b.fresh) a2 (by nx)
  have step3 : P.step orc { mem := m2, made := kk, stack := [fr1.next], status := .running } =
      { mem := m2.release fr1.next, made := kk, stack := [], status := .ret (some (it.shift (4 * v.size))) } :=
    step_ret' (by simp [fr1, fr, endFn]) v12.next.operand
  have hrun : P.run orc 3 (endFn.call m [.ptr pb off 0] kk) =
      { mem := m2.release fr1.next, made := kk, stack := [], status := .ret (some (it.shift (4 * v.size))) } := by
    rw [enter_call kk acc, run_three, step1, step2, step3]
  refine ⟨3, .ret (some _), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := fr1.next) rfl
  exact ⟨⟨it, ri, rfl⟩, h.of_keepsAll kF.all fresh, Loads.of_all kF.all freshF nextF deadF⟩

/-! ## `back()` -/

/-- On a return, the model's `back` reads `x`, the list's last value, and the result points to the last
slot of the storage, which reads `x`; on a trap, the model's `back` traps, the `Vec` empty. Either way
the call only loads. -/
def BackReadPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some r), m' => ∃ x hb, v.back = .ok x ∧ l.getLast? = some x ∧ Owns m pb off hb ∧
      r = .ptr hb (4 * (v.size - 1)) 0 ∧ m'.read r i32 = some (.int x) ∧ VecAt m' pb off v l ∧ Loads m m'
  | .trap, m' => v.back = .trap ∧ VecAt m' pb off v l ∧ KeepsAll m.next m m'
  | _, _ => False

-- The proof is `VecInt.backMut_correct`'s, whose function has the same body.
theorem back_correct (P : Program) (found : P.find rawFn.name = some rawFn) (pb off : Nat) (v : TbcDs.Vec Int)
    (l : List Int) : Triple P backFn (VecPre pb off v l) (BackReadPost pb off v l) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : backFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, backFn, MemTy.admits]
  let mE := (m.allocLocals backFn.locals [.ptr pb off 0]).1
  let fr := entry backFn m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, `0` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, backFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, backFn]) h1 (by simp [fr, backFn])
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» u64.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by omega) (by omega)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (live_slot h1 (by simp [fr, backFn]) : Slot m1 fr1 1 mE.next u64).store
    (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, backFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) (wrap64 (a := 0) (by omega))) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b lt => o2 b (by nx)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm)
  have v02 : Val m2 fr1.next 0 (m.next + 0) .ptr (.ptr pb off 0) := (v01.of_block_eq (o2 _ (by nx))).next
  -- `live 2`, `size_ != 0` into it.
  let fr2 := fr1.next
  have h2 : fr2.locals[2]? = some (m.next + 2) := by simp [fr2, fr1, fr, backFn]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := bool)
    (by simp [fr2, fr1, fr, backFn]) h2 (by simp [fr2, fr1, fr, backFn])
  let m3 := (m2.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  have e_m3 : m3.next = m2.next + 1 := by simp [m3]
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have n2' : m2.next = m.next + 8 := by rw [n2]; simp [nextE]
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h2 _
  have v03 : Val m3 fr3 0 (m.next + 0) .ptr (.ptr pb off 0) := v02.live (by decide) (by omega) (by omega)
  have v13 : Val m3 fr3 1 mE.next u64 (.int 0) := v12.next.live (by decide) (by nx) (by omega)
  have rs3 : m3.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
    rw [I3.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size
  obtain ⟨m3', op3, hl3, -, nx3, -, -⟩ :=
    operand_field v03.loc v03.own v03.read ((I3.keeps.root pb n plt id root).canRead off) rs3
  let c : Int := if v.size = 0 then 0 else 1
  obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ :=
    ((live_slot h2 (by simp [fr2, fr1, fr, backFn]) : Slot m3 fr3 2 m2.next bool).of_load hl3).store (v := .int c)
      (by simp only [c]; split <;> rfl)
  have step4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, backFn]) (by simp)
      (exec_assign (rvalue_binop' (int_of_operand op3) (v13.of_load hl3).int (ne_eval (b := 0) (by omega) (by omega))) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    (I3.load hl3).local_ (fun b lt => o4 b (by omega)) (f4 (I3.load hl3).fresh) a4 (by omega)
  let fr5 := fr3.next.jump (if c = 0 then 1 else 2)
  have step5 : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
      { mem := m4, made := k, stack := [fr5], status := .running } :=
    step_branch' (by simp [fr3, fr2, fr1, fr, backFn]) v24.next.int
  have hrun : ∀ j, P.run orc (5 + j) (backFn.call m [.ptr pb off 0] k) =
      P.run orc j { mem := m4, made := k, stack := [fr5], status := .running } := by
    intro j
    rw [enter_call k acc, show 5 + j = 1 + (1 + (1 + (1 + (1 + j)))) by omega, run_add, run_one, step1, run_add, run_one,
      step2, run_add, run_one, step3, run_add, run_one, step4, run_add, run_one, step5]
  have n4' : m4.next = m.next + 9 := by rw [n4, nx3]; simp [m3, n2']
  by_cases z : v.size = 0
  · have c0 : c = 0 := by simp [c, z]
    have hT : P.run orc 6 (backFn.call m [.ptr pb off 0] k) =
        { mem := m4, made := k, stack := [fr5], status := .trap } := by
      rw [show 6 = 5 + 1 from rfl, hrun, run_one]
      exact step_trap' (r := "telar check: size_ != 0") (by simp [fr5, c0, fr3, fr2, fr1, fr, backFn])
    refine ⟨6, .trap, by rw [hT]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hT]
    have ka := I4.keeps.all
    exact ⟨(TbcDs.Vec.back_rep h.rep).2 (List.eq_nil_of_length_eq_zero (by rw [← h.rep.1]; exact z)),
      h.of_keepsAll ka fresh, ka⟩
  · have c1 : c = 1 := by simp [c, z]
    obtain ⟨it, ri, hi⟩ := h.items
    obtain ⟨hb', rfl, hne, ha⟩ : ∃ hb', it = .ptr hb' 0 0 ∧ hb' ≠ pb ∧ HeapArr m hb' v.raw := by
      rcases hi with ⟨-, c0⟩ | hi
      · omega
      · exact hi
    have hlt := ha.lt fresh
    -- `live 3`, `tbc::raw(items_)` into it.
    have h3 : fr5.locals[3]? = some (m.next + 3) := by simp [fr5, fr3, fr2, fr1, fr, backFn]
    have step6 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr5) (m := m4) (ty := .ptr)
      (by simp [fr5, c1, fr3, fr2, fr1, fr, backFn]) h3 (by simp [fr5, fr3, fr2, fr1, fr, backFn])
    let m6 := (m4.endBlock (m.next + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m6 : m6.next = m4.next + 1 := by simp [m6]
    let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m4.next }.next
    have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I4.live h3 _
    have v06 : Val m6 fr6 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((v03.of_load hl3).of_block_eq (o4 _ (by omega))).next.jump _).live (by decide) (by omega) (by omega)
    have ri6 : m6.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb' 0 0) := by
      rw [I6.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ri
    obtain ⟨m6', op6, hl6, -, nx6, -, -⟩ :=
      operand_field v06.loc v06.own v06.read ((I6.keeps.root pb n plt id root).canRead off) ri6
    have eval6 : m6.operands fr6 [.copy (.«at» 0 8 .ptr)] = .ok (m6', [.ptr hb' 0 0]) := by
      simp only [Mem.operands, op6, Res.ok_bind, Res.pure_eq]
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc) (s := { mem := m6, made := k, stack := [fr6], status := .running })
      (dest := some (.var 3)) (raw_correct P (.ptr hb' 0 0)) rfl rfl
      (by simp [fr6, fr5, c1, fr3, fr2, fr1, fr, backFn, rawFn]) eval6 found ⟨(I6.load hl6).fresh, rfl, rfl⟩
    cases r7 with
    | trap => exact hp7.elim
    | unwind _ => exact hp7.elim
    | ret rv =>
    cases rv with
    | none => exact hp7.elim
    | some w =>
    obtain ⟨rfl, un7⟩ := hp7
    obtain ⟨k7, hs7⟩ := ha7.ret_ex
    have n6 : m6.next = m.next + 10 := by simp [m6, n4']
    have I7 : Inv [] (fun _ => False) m m7 fr6.locals :=
      (I6.load hl6).call (KeepsOut.of_eq fun b lt => un7.low b (by nx)) un7.gone un7.fresh un7.next
    obtain ⟨m8, hw8, v38, o8, n8, f8, a8⟩ :=
      (((live_slot h3 (by simp [fr5, fr3, fr2, fr1, fr, backFn]) : Slot m6 fr6 3 m4.next .ptr).of_load hl6).of_block_eq
        (un7.low _ (by nx))).store (v := .ptr hb' 0 0) rfl
    have stepR7 : P.step orc { mem := m7, made := k7, stack := [fr6], status := .ret (some (.ptr hb' 0 0)) } =
        { mem := m8, made := k7, stack := [fr6.next], status := .running } :=
      step_resume_some (g := rawFn.name) (args := [.copy (.«at» 0 8 .ptr)])
        (by simp [fr6, fr5, c1, fr3, fr2, fr1, fr, backFn, rawFn]) hw8
    have n7' : m7.next ≥ m.next + 10 := by have := un7.next; rw [nx6, n6] at this; omega
    have I8 : Inv [] (fun _ => False) m m8 fr6.locals :=
      I7.local_ (fun b lt => o8 b (by nx)) (f8 I7.fresh) a8 (Nat.le_of_eq n8.symm)
    have v08 : Val m8 fr6.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      ((((v06.of_load hl6).of_block_eq (un7.low _ (by nx))).of_block_eq
        (o8 _ (by nx)))).next
    -- `live 4`, `1` into it.
    let fr8 := fr6.next
    have h4 : fr8.locals[4]? = some (m.next + 4) := by simp [fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn]
    have step9 := step_live (P := P) (o := orc) (k := k7) (more := []) (fr := fr8) (m := m8) (ty := u64)
      (by simp [fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backFn]) h4 (by simp [fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn])
    let m9 := (m8.endBlock (m.next + 4)).alloc (Blk.fresh .«local» u64.width)
    have e_m9 : m9.next = m8.next + 1 := by simp [m9]
    let fr9 : Frame := { fr8 with locals := fr8.locals.set 4 m8.next }.next
    have I9 : Inv [] (fun _ => False) m m9 fr9.locals := I8.live h4 _
    obtain ⟨m10, hw10, v410, o10, n10, f10, a10⟩ :=
      (live_slot h4 (by simp [fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn]) : Slot m9 fr9 4 m8.next u64).store
        (v := .int 1) rfl
    have step10 : P.step orc { mem := m9, made := k7, stack := [fr9], status := .running } =
        { mem := m10, made := k7, stack := [fr9.next], status := .running } :=
      step_stmt (by simp [fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backFn]) (by simp)
        (exec_assign (rvalue_cast_eq (int_const 1) (wrap64 (a := 1) (by omega))) hw10)
    have I10 : Inv [] (fun _ => False) m m10 fr9.locals :=
      I9.local_ (fun b lt => o10 b (by nx)) (f10 I9.fresh) a10 (Nat.le_of_eq n10.symm)
    have v010 : Val m10 fr9.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      ((v08.live (by decide) (by omega) (by nx)).of_block_eq (o10 _ (by nx))).next
    have v310 : Val m10 fr9.next 3 m4.next .ptr (.ptr hb' 0 0) :=
      ((v38.next.live (by decide) (by nx) (by nx)).of_block_eq
        (o10 _ (by nx))).next
    -- `live 5`, `size_ - 1` into it.
    let fr10 := fr9.next
    have h5 : fr10.locals[5]? = some (m.next + 5) := by simp [fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn]
    have step11 := step_live (P := P) (o := orc) (k := k7) (more := []) (fr := fr10) (m := m10) (ty := u64)
      (by simp [fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backFn]) h5
      (by simp [fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn])
    let m11 := (m10.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
    have e_m11 : m11.next = m10.next + 1 := by simp [m11]
    let fr11 : Frame := { fr10 with locals := fr10.locals.set 5 m10.next }.next
    have I11 : Inv [] (fun _ => False) m m11 fr11.locals := I10.live h5 _
    have v011 : Val m11 fr11 0 (m.next + 0) .ptr (.ptr pb off 0) := v010.live (by decide) (by omega) (by nx)
    have v311 : Val m11 fr11 3 m4.next .ptr (.ptr hb' 0 0) := v310.live (by decide) (by nx)
      (by nx)
    have v411 : Val m11 fr11 4 m8.next u64 (.int 1) := v410.next.live (by decide) (by omega) (by nx)
    have rs11 : m11.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
      rw [I11.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size
    obtain ⟨m11', op11, hl11, -, nx11, -, -⟩ :=
      operand_field v011.loc v011.own v011.read ((I11.keeps.root pb n plt id root).canRead off) rs11
    obtain ⟨m12, hw12, v512, o12, n12, f12, a12⟩ :=
      ((live_slot h5 (by simp [fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn]) :
        Slot m11 fr11 5 m10.next u64).of_load hl11).store (v := .int ((v.size - 1 : Nat) : Int)) (by
          simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step12 : P.step orc { mem := m11, made := k7, stack := [fr11], status := .running } =
        { mem := m12, made := k7, stack := [fr11.next], status := .running } :=
      step_stmt (by simp [fr11, fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backFn]) (by simp)
        (exec_assign (rvalue_binop' (int_of_operand op11) (v411.of_load hl11).int (sub_eval (b := 1) (by omega) (by omega)))
          hw12)
    have I12 : Inv [] (fun _ => False) m m12 fr11.locals :=
      (I11.load hl11).local_ (fun b lt => o12 b (by nx)) (f12 (I11.load hl11).fresh) a12
        (Nat.le_of_eq n12.symm)
    have v312 : Val m12 fr11.next 3 m4.next .ptr (.ptr hb' 0 0) :=
      ((v311.of_load hl11).of_block_eq (o12 _ (by nx))).next
    -- `live 6`, `items + (size_ - 1)` into it, returned.
    let fr12 := fr11.next
    have h6 : fr12.locals[6]? = some (m.next + 6) := by
      simp [fr12, fr11, fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn]
    have step13 := step_live (P := P) (o := orc) (k := k7) (more := []) (fr := fr12) (m := m12) (ty := .ptr)
      (by simp [fr12, fr11, fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backFn]) h6
      (by simp [fr12, fr11, fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn])
    let m13 := (m12.endBlock (m.next + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m13 : m13.next = m12.next + 1 := by simp [m13]
    let fr13 : Frame := { fr12 with locals := fr12.locals.set 6 m12.next }.next
    have I13 : Inv [] (fun _ => False) m m13 fr13.locals := I12.live h6 _
    have v313 : Val m13 fr13 3 m4.next .ptr (.ptr hb' 0 0) := v312.live (by decide) (by nx)
      (by nx)
    have v513 : Val m13 fr13 5 m10.next u64 (.int ((v.size - 1 : Nat) : Int)) :=
      v512.next.live (by decide) (by nx) (by nx)
    have ha13 : HeapArr m13 hb' v.raw := ha.of_keepsOut I13.keeps hlt id (by simp)
    have off13 : m13.offset (.ptr hb' 0 0) ((v.size - 1 : Nat) : Int) 4 = .ok (.ptr hb' (0 + (v.size - 1) * 4) 0) :=
      offset_scaled _ 4 ha13.own.1 (by rw [ha13.size]; omega)
    obtain ⟨m14, hw14, v614, o14, n14, f14, a14⟩ :=
      (live_slot h6 (by simp [fr12, fr11, fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backFn]) :
        Slot m13 fr13 6 m12.next .ptr).store (v := .ptr hb' (0 + (v.size - 1) * 4) 0) rfl
    have step14 : P.step orc { mem := m13, made := k7, stack := [fr13], status := .running } =
        { mem := m14, made := k7, stack := [fr13.next], status := .running } :=
      step_stmt (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backFn]) (by simp)
        (exec_assign (rvalue_offset' v313.operand v513.int off13) hw14)
    have I14 : Inv [] (fun _ => False) m m14 fr13.locals :=
      I13.local_ (fun b lt => o14 b (by nx)) (f14 I13.fresh) a14
        (Nat.le_of_eq n14.symm)
    have step15 : P.step orc { mem := m14, made := k7, stack := [fr13.next], status := .running } =
        { mem := m14.release fr13.next, made := k7, stack := [],
          status := .ret (some (.ptr hb' (0 + (v.size - 1) * 4) 0)) } :=
      step_ret' (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backFn])
        v614.next.operand
    have hrunR : P.run orc (5 + (1 + (n7 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + 1)))))))))) (backFn.call m [.ptr pb off 0] k) =
        { mem := m14.release fr13.next, made := k7, stack := [],
          status := .ret (some (.ptr hb' (0 + (v.size - 1) * 4) 0)) } := by
      rw [hrun, run_add, run_one, step6, run_add, hs7, run_add, run_one, stepR7, run_add, run_one, step9, run_add, run_one,
        step10, run_add, run_one, step11, run_add, run_one, step12, run_add, run_one, step13, run_two, step14, step15]
    refine ⟨_, .ret (some (.ptr hb' (0 + (v.size - 1) * 4) 0)), by rw [hrunR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrunR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I14.release (fr := fr13.next) rfl
    have ka := kF.all
    have ne : l ≠ [] := fun e => z (by rw [h.rep.1, e]; rfl)
    obtain ⟨x, bx, lx⟩ := (TbcDs.Vec.back_rep h.rep).1 ne
    have sx : v.raw.slot (v.size - 1) = some x := by
      rw [h.rep.2.2, h.rep.1, ← List.getLast?_eq_getElem?]; exact lx
    refine ⟨x, hb', bx, lx, ri, by rw [show 0 + (v.size - 1) * 4 = 4 * (v.size - 1) by omega], ?_,
      h.of_keepsAll ka fresh, Loads.of_all ka freshF nextF deadF⟩
    rw [show 0 + (v.size - 1) * 4 = 4 * (v.size - 1) by omega, (ka .null 0).read _ _ _ _ hlt fun _ _ _ e => by cases e]
    exact (ha.slot (v.size - 1) x (by omega) sx).1


/-! ## `front()` and `frontMut()` -/

/-- On a return, the model's `front` reads `x`, the list's first value, and the result points to the first
slot of the storage, which reads `x`; on a trap, the model's `front` traps, the `Vec` empty. Either way the
call only loads. -/
def FrontPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some r), m' => ∃ x hb, v.front = .ok x ∧ l.head? = some x ∧ Owns m pb off hb ∧ r = .ptr hb 0 0 ∧
      m'.read r i32 = some (.int x) ∧ VecAt m' pb off v l ∧ Loads m m'
  | .trap, m' => v.front = .trap ∧ VecAt m' pb off v l ∧ KeepsAll m.next m m'
  | _, _ => False

/-- `front()` and `frontMut()`: `operator[](0)` and `atMut(0)`, the function `g`. -/
theorem front_core (P : Program) (f g : Func) (gn : String) (hl : f.locals = [.val .ptr, .val u64, .val .ptr])
    (hp : f.params = 1)
    (hb : f.blocks = [{ stmts := [.live 1, .assign (.var 1) (.cast ⟨64, false⟩ (.const 0)), .live 2,
      .call (some (.var 2)) gn [(.copy (.var 0)), (.copy (.var 1))]], term := .ret (some (.copy (.var 2))), unwind := none }])
    (found : P.find gn = some g) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int)
    (spec : Triple P g (IndexPre pb off v l 0) (IndexPost pb off v l 0)) :
    Triple P f (VecPre pb off v l) (FrontPost pb off v l) := by
  intro orc m vs kk ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  have acc : f.accepts [.ptr pb off 0] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let mE := (m.allocLocals f.locals [.ptr pb off 0]).1
  let fr := entry f m
  have nextE : mE.next = m.next + 3 := by rw [enter_next, hl]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, `0` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, hl]
  have step1 := step_live (P := P) (o := orc) (k := kk) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, hb]) h1 (by simp [fr, hl])
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» u64.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (live_slot h1 (by simp [fr, hl]) : Slot m1 fr1 1 mE.next u64).store
    (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := kk, stack := [fr1], status := .running } =
      { mem := m2, made := kk, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, hb]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b lt => o2 b (by nx)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm)
  -- `live 2`, and the call into it.
  let fr2 := fr1.next
  have h2 : fr2.locals[2]? = some (m.next + 2) := by simp [fr2, fr1, fr, hl]
  have step3 := step_live (P := P) (o := orc) (k := kk) (more := []) (fr := fr2) (m := m2) (ty := .ptr)
    (by simp [fr2, fr1, fr, hb]) h2 (by simp [fr2, fr1, fr, hl])
  let m3 := (m2.endBlock (m.next + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have n2' : m2.next = m.next + 4 := by rw [n2]; simp [nextE]
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h2 _
  have v03 : Val m3 fr3 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (v01.of_block_eq (o2 _ (by nx))).next.live (by decide) (by omega) (by omega)
  have v13 : Val m3 fr3 1 mE.next u64 (.int 0) := v12.next.live (by decide) (by nx) (by omega)
  have s23 : Slot m3 fr3 2 m2.next .ptr := live_slot h2 (by simp [fr2, fr1, fr, hl])
  have n3 : m3.next = m.next + 5 := by simp [m3, n2']
  have eval : m3.operands fr3 [.copy (.var 0), .copy (.var 1)] = .ok (m3, [.ptr pb off 0, .int 0]) := by
    simp only [Mem.operands, v03.operand, v13.operand, Res.ok_bind, Res.pure_eq]
  have hrun : ∀ j, P.run orc (3 + j) (f.call m [.ptr pb off 0] kk) =
      P.run orc j { mem := m3, made := kk, stack := [fr3], status := .running } := by
    intro j; rw [enter_call kk acc, run_add, run_three, step1, step2, step3]
  have ka3 := I3.keeps.all
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := { mem := m3, made := kk, stack := [fr3], status := .running })
    (dest := some (.var 2)) spec rfl rfl (by simp [fr3, fr2, fr1, fr, hb]) eval found
    ⟨I3.fresh, rfl, h.of_keepsAll ka3 fresh, by decide⟩
  cases r4 with
  | unwind _ => exact hp4.elim
  | trap =>
    obtain ⟨g0, hv, ka⟩ := hp4
    obtain ⟨e1, e2, e3⟩ := ha4
    refine ⟨3 + n4, .trap, by rw [hrun]; exact ⟨e2, e3⟩, ?_⟩
    rw [hrun, e1]
    exact ⟨g0, hv, ka3.trans (ka.mono I3.next)⟩
  | ret rv =>
  cases rv with
  | none => exact hp4.elim
  | some w =>
  obtain ⟨x, hb', gx, lx, ow, rfl, rx, -, ld⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals := I3.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
  obtain ⟨m5, hw5, v25, o5, n5, f5, a5⟩ := (s23.of_keeps (ld.keeps .null 0) (by omega)).store (v := .ptr hb' (4 * 0) 0) rfl
  have stepR : P.step orc { mem := m4, made := k4, stack := [fr3], status := .ret (some (.ptr hb' (4 * 0) 0)) } =
      { mem := m5, made := k4, stack := [fr3.next], status := .running } :=
    step_resume_some (g := gn) (args := [.copy (.var 0), .copy (.var 1)]) (by simp [fr3, fr2, fr1, fr, hb]) hw5
  have I5 : Inv [] (fun _ => False) m m5 fr3.locals :=
    I4.local_ (fun b lt => o5 b (by nx)) (f5 I4.fresh) a5 (Nat.le_of_eq n5.symm)
  have stepE : P.step orc { mem := m5, made := k4, stack := [fr3.next], status := .running } =
      { mem := m5.release fr3.next, made := k4, stack := [], status := .ret (some (.ptr hb' (4 * 0) 0)) } :=
    step_ret' (by simp [fr3, fr2, fr1, fr, hb]) v25.next.operand
  have hR : P.run orc (3 + (n4 + 2)) (f.call m [.ptr pb off 0] kk) =
      { mem := m5.release fr3.next, made := k4, stack := [], status := .ret (some (.ptr hb' (4 * 0) 0)) } := by
    rw [hrun, run_add, hs4, run_two, stepR, stepE]
  refine ⟨_, .ret (some _), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I5.release (fr := fr3.next) rfl
  have hlt : hb' < m.next := ((h.owns_ne (by unfold Owns at ow ⊢; rwa [(ka3 .null 0).read _ _ _ _ plt
    fun _ _ _ e => by cases e] at ow)).2.lt fresh)
  have rx0 : m.read (.ptr hb' (4 * 0) 0) i32 = some (.int x) := by
    rw [← (ka3 .null 0).read _ _ _ _ hlt (fun _ _ _ e => by cases e), ← ld.read _ _ _ _ (by omega)]; exact rx
  refine ⟨x, hb', by unfold TbcDs.Vec.front; exact gx, by rw [List.head?_eq_getElem?]; exact lx,
    by unfold Owns at ow ⊢; rwa [(ka3 .null 0).read _ _ _ _ plt fun _ _ _ e => by cases e] at ow, by simp,
    by rw [(kF.all .null 0).read _ _ _ _ hlt fun _ _ _ e => by cases e]; exact rx0,
    h.of_keepsAll kF.all fresh, Loads.of_all kF.all freshF nextF deadF⟩

theorem front_correct (P : Program) (found : P.find operator__Fn.name = some operator__Fn)
    (found_r : P.find rawFn.name = some rawFn) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P frontFn (VecPre pb off v l) (FrontPost pb off v l) :=
  front_core P frontFn operator__Fn operator__Fn.name rfl rfl rfl found pb off v l (index_correct P found_r pb off v l 0)

theorem frontMut_correct (P : Program) (found : P.find atMutFn.name = some atMutFn)
    (found_r : P.find rawFn.name = some rawFn) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P frontMutFn (VecPre pb off v l) (FrontPost pb off v l) :=
  front_core P frontMutFn atMutFn atMutFn.name rfl rfl rfl found pb off v l (atMut_correct P found_r pb off v l 0)

/-! ## The spans of `int`

`std::to_address`, `std::span<int>(int*, size_t)` and `ds::spanOver<int>`, and their `const int` twins, as
`TbcHeap/MapLeaf.lean` proves them for the spans of a `Map` over any program: its kit, instantiated at the
functions of `TbcHeap/Lowered/DsInt.lean`.
-/

theorem toAddressConstInt_correct (P : Program) (found : P.find __to_addressFn.name = some __to_addressFn) :
    ∀ q, Triple P to_addressFn (IdPre q) (IdPost q) :=
  leaf_toAddr_core P to_addressFn.name to_addressFn.display __to_addressFn.name __to_addressFn found
    (leaf_id_core P __to_addressFn.name __to_addressFn.display)

theorem toAddressInt_correct (P : Program) (found : P.find __to_addressFn_2.name = some __to_addressFn_2) :
    ∀ q, Triple P to_addressFn_2 (IdPre q) (IdPost q) :=
  leaf_toAddr_core P to_addressFn_2.name to_addressFn_2.display __to_addressFn_2.name __to_addressFn_2 found
    (leaf_id_core P __to_addressFn_2.name __to_addressFn_2.display)

theorem spanCtorConstInt_correct (P : Program) (found_t : P.find to_addressFn.name = some to_addressFn)
    (found : P.find __to_addressFn.name = some __to_addressFn) (r p : Value) (n : Nat) :
    Triple P spanFn_4 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanCtor_core P spanFn_4.name spanFn_4.display to_addressFn.name to_addressFn found_t
    (toAddressConstInt_correct P found) r p n

theorem spanCtorInt_correct (P : Program) (found_t : P.find to_addressFn_2.name = some to_addressFn_2)
    (found : P.find __to_addressFn_2.name = some __to_addressFn_2) (r p : Value) (n : Nat) :
    Triple P spanFn_5 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanCtor_core P spanFn_5.name spanFn_5.display to_addressFn_2.name to_addressFn_2 found_t
    (toAddressInt_correct P found) r p n

theorem spanOverConstInt_correct (P : Program) (found_s : P.find spanFn_4.name = some spanFn_4)
    (found_t : P.find to_addressFn.name = some to_addressFn) (found : P.find __to_addressFn.name = some __to_addressFn)
    (r p : Value) (n : Nat) : Triple P spanOverFn (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanOver_core P spanOverFn.name spanOverFn.display spanFn_4.name spanFn_4 found_s
    (spanCtorConstInt_correct P found_t found) r p n

theorem spanOverInt_correct (P : Program) (found_s : P.find spanFn_5.name = some spanFn_5)
    (found_t : P.find to_addressFn_2.name = some to_addressFn_2)
    (found : P.find __to_addressFn_2.name = some __to_addressFn_2)
    (r p : Value) (n : Nat) : Triple P spanOverFn_2 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanOver_core P spanOverFn_2.name spanOverFn_2.display spanFn_5.name spanFn_5 found_s
    (spanCtorInt_correct P found_t found) r p n

/-! ## `view()` and `viewMut()` -/

/-- A `Vec` across a call that keeps everything below `N` but `n` bytes at `p`, in a block apart from the
`Vec`'s and its storage's. -/
theorem vecAt_of_keeps_apart {N : Nat} {m m' : Mem} {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} {p : Value}
    {n : Nat} (h : VecAt m pb off v l) (k : Keeps N m m' p n) (fresh : m.Fresh) (le : m.next ≤ N) (ap : Apart p pb)
    (aph : ∀ hb, Owns m pb off hb → Apart p hb) : VecAt m' pb off v l :=
  h.of_reads (fun o ty _ => k.read _ _ _ _ (by have := h.lt fresh; omega) fun a b c e => Or.inl (ap a b c e))
    (fun n r => k.root _ _ (by have := h.lt fresh; omega) r)
    fun hb ow _ ha => ha.of_keeps k (by have := ha.lt fresh; omega) (aph hb ow)

/-- What `view()` and `viewMut()` need: a fresh memory; the result's place, the root of a block of the
caller with 16 bytes there, in a block apart from the `Vec`'s and its storage's, as `PopPre` keeps it (a
`std::span` is returned in registers, so no `sret noalias` asks for it); and `this` designating a `Vec`. -/
def ViewPre (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb off 0] ∧ VecAt m pb off v l ∧
    ∃ rb roff nr, r = .ptr rb roff 0 ∧ m.Root rb nr ∧ roff + 16 ≤ nr ∧ rb ≠ pb ∧ ∀ hb, Owns m pb off hb → rb ≠ hb

/-- It returns, the result a span of the `Vec`'s values: its data `items_`, null when there is no storage,
and its size the model's; the `Vec` is as it was, and nothing else below the call changed but the
result's 16 bytes. -/
def ViewPost (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ it, m.read (.ptr pb (off + 8) 0) .ptr = some it ∧ m'.read r .ptr = some it ∧
      m'.read (r.shift 8) u64 = some (.int v.size) ∧ VecAt m' pb off v l ∧ Writes m m' r 16
  | _, _ => False

/-- `view()` and `viewMut()`: `spanOver(items_, size_)`, the function `g`, into the result. -/
theorem view_core (P : Program) (f g : Func) (gn : String) (hl : f.locals = [.val .ptr, .val .ptr]) (hp : f.params = 2)
    (hb : f.blocks = [{ stmts := [.call none gn [(.copy (.var 0)), (.copy (.«at» 1 8 .ptr)),
      (.copy (.«at» 1 16 (.int ⟨64, false⟩)))]], term := .ret none, unwind := none }])
    (found : P.find gn = some g) (spec : ∀ r p n, Triple P g (SpanCtorPre r p n) (SpanCtorPost r p n))
    (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P f (ViewPre r pb off v l) (ViewPost r pb off v l) := by
  intro orc m vs kk ⟨fresh, hvs, h, rb, roff, nr, hr, rroot, rfits, rne, rnh⟩
  subst hvs hr
  have plt := h.lt fresh
  have rlt : rb < m.next := fresh.lt_of_canRead (rroot.canRead roff)
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨it, ri, hi⟩ := h.items
  have acc : f.accepts [.ptr rb roff 0, .ptr pb off 0] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let rs : List (Value × Nat) := [(.ptr rb roff 0, 16)]
  let mE := (m.allocLocals f.locals [.ptr rb roff 0, .ptr pb off 0]).1
  let fr := entry f m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb roff 0) := enter_param (by rw [hl]; rfl) rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  have rootE : mE.Root pb n := Mem.Root.of_block_eq (enter_low plt) root
  obtain ⟨mA, opA, hlA, rdA, -, -, othA⟩ := operand_field v1.loc v1.own v1.read (rootE.canRead off)
    (by rw [read_of_block_eq (enter_low plt)]; exact ri)
  have v1A := v1.of_load hlA
  obtain ⟨mB, opB, hlB, rdB, -, -, othB⟩ := operand_field v1A.loc v1A.own v1A.read
    ((load_keeps_root hlA rootE).canRead off) (by rw [rdA, read_of_block_eq (enter_low plt)]; exact h.size)
  have v0B := (v0.of_load hlA).of_load hlB
  have eval : mE.operands fr [.copy (.var 0), .copy (.«at» 1 8 .ptr), .copy (.«at» 1 16 u64)] =
      .ok (mB, [.ptr rb roff 0, it, .int v.size]) := by
    simp only [Mem.operands, v0.operand, opA, opB, Res.ok_bind, Res.pure_eq]
  have IB : Inv rs (fun _ => False) m mB fr.locals := (I0.load hlA).load hlB
  have kB := IB.keeps
  have rootB : mB.Root rb nr := kB.root rb nr rlt id rroot
  have pre : SpanCtorPre (.ptr rb roff 0) it v.size mB [.ptr rb roff 0, it, .int v.size] := by
    refine ⟨IB.fresh, rfl, Mem.Root.canWrite rootB roff, fun b o t e => by cases e; rw [rootB.2.1]; exact rfits,
      by omega, ?_⟩
    rcases hi with ⟨e, c0⟩ | ⟨hb', e, -, ha⟩
    · exact Or.inl ⟨e, by omega⟩
    · subst e
      exact Or.inr ⟨hb', 0, 0, rfl, ((ha.of_keepsOut kB (ha.lt fresh) id fun q hq _ _ _ e => by
        simp only [rs, List.mem_singleton] at hq; subst hq; cases e; exact Ne.symm (rnh hb' ri)).own.1)⟩
  obtain ⟨j1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := mE, made := kk, stack := [fr], status := .running })
    (dest := none) (spec (.ptr rb roff 0) it v.size) rfl rfl (by simp [fr, hb]) eval found pre
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨rp1, rn1, W⟩ := hp1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have I1 : Inv rs (fun _ => False) m m1 fr.locals :=
    IB.call (KeepsOut.of_keeps W.keeps ⟨16, List.mem_singleton_self _, Nat.le_refl _⟩) W.dead W.fresh W.next
  have stR : P.step orc { mem := m1, made := k1, stack := [fr], status := .ret none } =
      { mem := m1, made := k1, stack := [fr.next], status := .running } :=
    step_resume (g := gn) (args := [.copy (.var 0), .copy (.«at» 1 8 .ptr), .copy (.«at» 1 16 u64)]) (by simp [fr, hb])
  have stE : P.step orc { mem := m1, made := k1, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr, hb])
  have hrun : P.run orc (j1 + 2) (f.call m [.ptr rb roff 0, .ptr pb off 0] kk) =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } := by
    rw [enter_call kk acc, run_add, hs1, run_two, stR, stE]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr.next) rfl
  have bF : (m1.release fr.next).blocks rb = m1.blocks rb := release_low (fr := fr.next) I1.above rlt
  have k := kF.single
  refine ⟨it, ri, by rw [read_of_block_eq bF]; exact rp1, by rw [Value.shift, read_of_block_eq bF]; exact rn1,
    vecAt_of_keeps_apart h k fresh (Nat.le_refl _) (fun _ _ _ e => by cases e; exact Ne.symm rne)
      (fun hb ow _ _ _ e => by cases e; exact Ne.symm (rnh hb ow)),
    ⟨k, canWrite_of_block_eq bF W.write, freshF, nextF, deadF⟩⟩

theorem view_correct (P : Program) (found : P.find spanOverFn.name = some spanOverFn)
    (found_s : P.find spanFn_4.name = some spanFn_4) (found_t : P.find to_addressFn.name = some to_addressFn)
    (found_a : P.find __to_addressFn.name = some __to_addressFn) (r : Value) (pb off : Nat) (v : TbcDs.Vec Int)
    (l : List Int) : Triple P viewFn (ViewPre r pb off v l) (ViewPost r pb off v l) :=
  view_core P viewFn spanOverFn spanOverFn.name rfl rfl rfl found (spanOverConstInt_correct P found_s found_t found_a)
    r pb off v l

theorem viewMut_correct (P : Program) (found : P.find spanOverFn_2.name = some spanOverFn_2)
    (found_s : P.find spanFn_5.name = some spanFn_5) (found_t : P.find to_addressFn_2.name = some to_addressFn_2)
    (found_a : P.find __to_addressFn_2.name = some __to_addressFn_2) (r : Value) (pb off : Nat) (v : TbcDs.Vec Int)
    (l : List Int) : Triple P viewMutFn (ViewPre r pb off v l) (ViewPost r pb off v l) :=
  view_core P viewMutFn spanOverFn_2 spanOverFn_2.name rfl rfl rfl found (spanOverInt_correct P found_s found_t found_a)
    r pb off v l

/-! ## Over the lowered program -/

theorem program_finds_read :
    program.find rawFn.name = some rawFn ∧ program.find operator__Fn.name = some operator__Fn ∧
      program.find atMutFn.name = some atMutFn ∧ program.find spanOverFn.name = some spanOverFn ∧
      program.find spanOverFn_2.name = some spanOverFn_2 ∧ program.find spanFn_4.name = some spanFn_4 ∧
      program.find spanFn_5.name = some spanFn_5 ∧ program.find to_addressFn.name = some to_addressFn ∧
      program.find to_addressFn_2.name = some to_addressFn_2 ∧
      program.find __to_addressFn.name = some __to_addressFn ∧
      program.find __to_addressFn_2.name = some __to_addressFn_2 := by
  decide +kernel

theorem size_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program sizeFn (VecPre pb off v l) (SizePost pb off v l) := size_correct program pb off v l

theorem capacity_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program capacityFn (VecPre pb off v l) (CapacityPost pb off v l) := capacity_correct program pb off v l

theorem empty_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program emptyFn (VecPre pb off v l) (EmptyPost pb off v l) := empty_correct program pb off v l

theorem data_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program dataFn (VecPre pb off v l) (DataPost pb off v l) := data_correct program pb off v l

theorem dataMut_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program dataMutFn (VecPre pb off v l) (DataPost pb off v l) := dataMut_correct program pb off v l

theorem begin_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program beginFn (VecPre pb off v l) (DataPost pb off v l) := begin_correct program pb off v l

theorem end_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program endFn (VecPre pb off v l) (EndPost pb off v l) := end_correct program pb off v l

theorem memory_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program memoryFn (VecPre pb off v l) (MemoryPost pb off v l) := memory_correct program pb off v l

theorem front_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program frontFn (VecPre pb off v l) (FrontPost pb off v l) :=
  have h := program_finds_read
  front_correct program h.2.1 h.1 pb off v l

theorem frontMut_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program frontMutFn (VecPre pb off v l) (FrontPost pb off v l) :=
  have h := program_finds_read
  frontMut_correct program h.2.2.1 h.1 pb off v l

theorem back_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program backFn (VecPre pb off v l) (BackReadPost pb off v l) :=
  back_correct program program_finds_read.1 pb off v l

theorem backMut_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program backMutFn (VecPre pb off v l) (BackPost pb off v l) :=
  backMut_correct program program_finds_read.1 pb off v l

theorem view_program (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program viewFn (ViewPre r pb off v l) (ViewPost r pb off v l) :=
  have h := program_finds_read
  view_correct program h.2.2.2.1 h.2.2.2.2.2.1 h.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2.1 r pb off v l

theorem viewMut_program (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program viewMutFn (ViewPre r pb off v l) (ViewPost r pb off v l) :=
  have h := program_finds_read
  viewMut_correct program h.2.2.2.2.1 h.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2.2 r pb off v l

end TbcHeap.Lowered.VecRead
