import TbcHeap.Flow
import TbcHeap.MapIter

/-!
# `ds::Map`'s `Iterator::operator++()`, `Map::end()` and `operator==` of two iterators

`operator++` (`operator__Fn`), `end() const` (`endFn`) and the hidden friend `operator==` of two
iterators (`operator__Fn_2`), as `TbcHeap/Lowered/MapInt.lean` holds them, against the model of
iteration in `TbcDs/MapIter.lean`, over the representation `IterAt` and `MapIterAt` of
`TbcHeap/MapIter.lean`; and the libc++ leaves `end()` calls: `span<const Entry>::data()`
(`dataFn_3`), `span<const Entry>::end()` (`endFn_2`), the `__wrap_iter` constructor (`__wrap_iterFn`),
its `operator->` (`operator_Fn_4`), and `to_address` of it (`to_addressFn`, `__to_addressFn`,
`__to_addressFn_2`).

What is proven:
- `inc_correct`: at the sentinel, where the model's `next` traps, it traps; else it moves the iterator
  to `next p`, the first full slot after `p` or the end, returns `this`, and writes nothing but the
  iterator's 16 bytes.
- `end_correct`: it constructs at the result's place the iterator at position `mask`, the sentinel,
  with `entry_` at the end of the entries (null for the empty map); the `Map` is as it was and nothing
  but the result's 16 bytes changes.
- `eq_correct`: of two iterators of one `Map`, at positions `p` and `p'`, it compares their `control_`
  pointers and returns `1` when `p = p'`, else `0`; nothing below the call changes.
-/

namespace TbcHeap.Lowered.MapIterEnd

open TbcHeap.Flow

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8 SpanSizePre ViewSizePost)
open TbcHeap.Lowered.MapInt
open TbcHeap.Lowered.MapIter
open TbcDs (Ctrl)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## Leaves that read -/

/-- What a function of a pointer needs: a fresh memory and the pointer. -/
def PtrPre (v : Value) (m : Mem) (vs : List Value) : Prop := m.Fresh ∧ vs = [v] ∧ MemTy.ptr.admits v = true

/-- What a reader of a pointer field needs: `this` into a block reached only through its root, whose
8 bytes there hold the pointer `e`. -/
def FieldPre (b o : Nat) (e : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr b o 0] ∧ m.Own b ∧ m.read (.ptr b o 0) .ptr = some e ∧ MemTy.ptr.admits e = true

/-- `std::__to_address<const Entry>(p)`: `p`. -/
theorem toAddrEntry_correct (P : Program) (v : Value) : Triple P __to_addressFn_2 (PtrPre v) (RetPost v) := by
  intro o m vs k ⟨fresh, hvs, adm⟩
  subst hvs
  have acc : __to_addressFn_2.accepts [v] = true := by simp [Func.accepts, __to_addressFn_2, adm]
  have v0 : Val (m.allocLocals __to_addressFn_2.locals [v]).1 (entry __to_addressFn_2 m) 0 (m.next + 0) .ptr v :=
    enter_param rfl rfl adm
  obtain ⟨st, U⟩ := ret_step (P := P) (o := o) (k := k) (Fr.enter fresh) v0 rfl
  have R : Reach P o (__to_addressFn_2.call m [v] k)
      { mem := ((m.allocLocals __to_addressFn_2.locals [v]).1).release (entry __to_addressFn_2 m), made := k,
        stack := [], status := .ret (some v) } := Reach.one (by rw [enter_call k acc]; exact st)
  exact R.done (r := .ret (some v)) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-- A function of `this` that returns the field at `+0`, as `span<const Entry>::data()` does. -/
theorem field0_correct (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = [{ stmts := [], term := .ret (some (.copy (.«at» 0 0 .ptr))), unwind := none }])
    (b o : Nat) (e : Value) : Triple P f (FieldPre b o e) (RetPost e) := by
  intro orc m vs k ⟨fresh, hvs, own, rd, adm⟩
  subst hvs
  have acc : f.accepts [.ptr b o 0] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  have v0 : Val (m.allocLocals f.locals [.ptr b o 0]).1 (entry f m) 0 (m.next + 0) .ptr (.ptr b o 0) :=
    enter_param (by rw [hl]; rfl) rfl
  have F0 : Fr m (m.allocLocals f.locals [.ptr b o 0]).1 (entry f m).locals := Fr.enter fresh
  have blt := own_lt own fresh
  have st := step_ret' (P := P) (o := orc) (k := k) (more := []) (fr := entry f m) (op := .copy (.«at» 0 0 .ptr))
    (by simp [Frame.term?, hb])
    (op_at v0 (Mem.Own.of_block_eq (F0.low b blt) own) (by rw [Nat.add_zero, read_of_block_eq (F0.low b blt)]; exact rd))
  have U : Untouched m (((m.allocLocals f.locals [.ptr b o 0]).1).release (entry f m)) :=
    Untouched.release F0.low F0.inv.fresh F0.inv.next F0.inv.conf F0.inv.above
  have R : Reach P orc (f.call m [.ptr b o 0] k)
      { mem := ((m.allocLocals f.locals [.ptr b o 0]).1).release (entry f m), made := k,
        stack := [], status := .ret (some e) } := Reach.one (by rw [enter_call k acc]; exact st)
  exact R.done (r := .ret (some e)) ⟨rfl, rfl⟩ ⟨rfl, U⟩

theorem spanDataEntry_correct (P : Program) (b o : Nat) (e : Value) :
    Triple P dataFn_3 (FieldPre b o e) (RetPost e) :=
  field0_correct P dataFn_3 rfl rfl rfl b o e

/-- `__wrap_iter::operator->()`: the pointer the iterator holds, through `__to_address`. -/
theorem wrapArrow_correct (P : Program) (found : P.find __to_addressFn_2.name = some __to_addressFn_2)
    (spec : ∀ v, Triple P __to_addressFn_2 (PtrPre v) (RetPost v)) (b o : Nat) (e : Value) :
    Triple P operator_Fn_4 (FieldPre b o e) (RetPost e) := by
  intro orc m vs k ⟨fresh, hvs, own, rd, adm⟩
  subst hvs
  have acc : operator_Fn_4.accepts [.ptr b o 0] = true := by simp [Func.accepts, operator_Fn_4, MemTy.admits]
  let fr := entry operator_Fn_4 m
  let mE := (m.allocLocals operator_Fn_4.locals [.ptr b o 0]).1
  have nE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr b o 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  have blt := own_lt own fresh
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) (ty := .ptr) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, k2, u2, R2⟩ := bits_call_ret (o := orc) (k := k) (fr := fr1) (dest := some (.var 1)) (spec e) rfl
    (operands_cons (op_at v0a (Mem.Own.of_block_eq (F1.low b blt) own)
      (by rw [Nat.add_zero, read_of_block_eq (F1.low b blt)]; exact rd)) operands_nil) found
    ⟨F1.inv.fresh, rfl, adm⟩
  obtain ⟨m3, st3, F3, v1, -, -, -⟩ := resume_step (P := P) (o := orc) (k := k2) (fr := fr1)
    (g := __to_addressFn_2.name) (args := [.copy (.«at» 0 0 .ptr)]) (v := e) F1 u2 s1 (by omega) (by omega) rfl adm
  obtain ⟨st4, U⟩ := ret_step (P := P) (o := orc) (k := k2) (fr := fr1.next) F3 v1 rfl
  have R : Reach P orc (operator_Fn_4.call m [.ptr b o 0] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3)
      |>.trans (Reach.one st4)
  exact R.done (r := .ret (some e)) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-- `__to_address(it)` of a `__wrap_iter`: `it.operator->()`, then `__to_address` of it. -/
theorem toAddrWrap_correct (P : Program) (found_arrow : P.find operator_Fn_4.name = some operator_Fn_4)
    (spec_arrow : ∀ b o e, Triple P operator_Fn_4 (FieldPre b o e) (RetPost e))
    (found_id : P.find __to_addressFn_2.name = some __to_addressFn_2)
    (spec_id : ∀ v, Triple P __to_addressFn_2 (PtrPre v) (RetPost v)) (b o : Nat) (e : Value) :
    Triple P __to_addressFn (FieldPre b o e) (RetPost e) := by
  intro orc m vs k ⟨fresh, hvs, own, rd, adm⟩
  subst hvs
  have acc : __to_addressFn.accepts [.ptr b o 0] = true := by simp [Func.accepts, __to_addressFn, MemTy.admits]
  let fr := entry __to_addressFn m
  let mE := (m.allocLocals __to_addressFn.locals [.ptr b o 0]).1
  have nE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr b o 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  have blt := own_lt own fresh
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) (ty := .ptr) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, k2, u2, R2⟩ := bits_call_ret (o := orc) (k := k) (fr := fr1) (dest := some (.var 1)) (spec_arrow b o e)
    rfl (operands_cons v0a.operand operands_nil) found_arrow
    ⟨F1.inv.fresh, rfl, Mem.Own.of_block_eq (F1.low b blt) own, by rw [read_of_block_eq (F1.low b blt)]; exact rd, adm⟩
  obtain ⟨m3, st3, F3, v1, e3, -, -⟩ := resume_step (P := P) (o := orc) (k := k2) (fr := fr1)
    (g := operator_Fn_4.name) (args := [.copy (.var 0)]) (v := e) F1 u2 s1 (by omega) (by omega) rfl adm
  let fr3 := fr1.next
  obtain ⟨m4, st4, F4, s2, e4, T4, -⟩ := live_step (P := P) (o := orc) (k := k2) (fr := fr3) (x := 2)
    (b0 := m.next + 2) (ty := .ptr) F3 rfl rfl rfl
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 2 m3.next }.next
  have v1d := T4 1 _ _ _ (by decide) (by omega) (by omega) v1
  obtain ⟨m5, k5, u5, R5⟩ := bits_call_ret (o := orc) (k := k2) (fr := fr4) (dest := some (.var 2)) (spec_id e) rfl
    (operands_cons v1d.operand operands_nil) found_id ⟨F4.inv.fresh, rfl, adm⟩
  obtain ⟨m6, st6, F6, v2, -, -, -⟩ := resume_step (P := P) (o := orc) (k := k5) (fr := fr4)
    (g := __to_addressFn_2.name) (args := [.copy (.var 1)]) (v := e) F4 u5 s2 (by omega) (by omega) rfl adm
  obtain ⟨st7, U⟩ := ret_step (P := P) (o := orc) (k := k5) (fr := fr4.next) F6 v2 rfl
  have R : Reach P orc (__to_addressFn.call m [.ptr b o 0] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3)
      |>.trans (Reach.one st4) |>.trans R5 |>.trans (Reach.one st6) |>.trans (Reach.one st7)
  exact R.done (r := .ret (some e)) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-- `std::to_address(it)` of a `__wrap_iter`: `__to_address(it)`. -/
theorem toAddr_correct (P : Program) (found : P.find __to_addressFn.name = some __to_addressFn)
    (spec : ∀ b o e, Triple P __to_addressFn (FieldPre b o e) (RetPost e)) (b o : Nat) (e : Value) :
    Triple P to_addressFn (FieldPre b o e) (RetPost e) := by
  intro orc m vs k ⟨fresh, hvs, own, rd, adm⟩
  subst hvs
  have acc : to_addressFn.accepts [.ptr b o 0] = true := by simp [Func.accepts, to_addressFn, MemTy.admits]
  let fr := entry to_addressFn m
  let mE := (m.allocLocals to_addressFn.locals [.ptr b o 0]).1
  have nE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr b o 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  have blt := own_lt own fresh
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) (ty := .ptr) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, k2, u2, R2⟩ := bits_call_ret (o := orc) (k := k) (fr := fr1) (dest := some (.var 1)) (spec b o e)
    rfl (operands_cons v0a.operand operands_nil) found
    ⟨F1.inv.fresh, rfl, Mem.Own.of_block_eq (F1.low b blt) own, by rw [read_of_block_eq (F1.low b blt)]; exact rd, adm⟩
  obtain ⟨m3, st3, F3, v1, -, -, -⟩ := resume_step (P := P) (o := orc) (k := k2) (fr := fr1)
    (g := __to_addressFn.name) (args := [.copy (.var 0)]) (v := e) F1 u2 s1 (by omega) (by omega) rfl adm
  obtain ⟨st4, U⟩ := ret_step (P := P) (o := orc) (k := k2) (fr := fr1.next) F3 v1 rfl
  have R : Reach P orc (to_addressFn.call m [.ptr b o 0] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3)
      |>.trans (Reach.one st4)
  exact R.done (r := .ret (some e)) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-! ## Leaves that write -/

/-- What the `__wrap_iter` constructor needs: `this`, 8 bytes of a block reached only through its root,
and the pointer. -/
def WrapPre (b o : Nat) (e : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr b o 0, e] ∧ m.Own b ∧ o + 8 ≤ (m.blocks b).size ∧ MemTy.ptr.admits e = true

/-- It stores the pointer, and writes nothing else. -/
def WrapPost (b o : Nat) (e : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read (.ptr b o 0) .ptr = some e ∧ Writes m m' (.ptr b o 0) 8
  | _, _ => False

theorem wrapCtor_correct (P : Program) (b o : Nat) (e : Value) :
    Triple P __wrap_iterFn (WrapPre b o e) (WrapPost b o e) := by
  intro orc m vs k ⟨fresh, hvs, own, fit, adm⟩
  subst hvs
  have acc : __wrap_iterFn.accepts [.ptr b o 0, e] = true := by
    have ha := adm
    simp [Func.accepts, __wrap_iterFn, MemTy.admits] at ha ⊢
    exact ha
  have blt := own_lt own fresh
  let L := (entry __wrap_iterFn m).locals
  let mE := (m.allocLocals __wrap_iterFn.locals [.ptr b o 0, e]).1
  have I0 : Inv [(.ptr b o 0, 8)] (fun _ => False) m mE L := Inv.enter fresh
  have v0 : Val mE (F __wrap_iterFn L 0 0) 0 (m.next + 0) .ptr (.ptr b o 0) := enter_param rfl rfl
  have v1 : Val mE (F __wrap_iterFn L 0 0) 1 (m.next + 1) .ptr e := enter_param rfl rfl adm
  have lo0 : Lo m.next m mE := fun c lt => enter_low lt
  obtain ⟨m1, st1, hs1, rd1, own1, -⟩ := assign_at (P := P) (o := orc) (k := k) (fn := __wrap_iterFn) (L := L) (b := 0)
    (i := 0) (r := 0) (off := 0) (ty := .ptr) (rv := .use (.copy (.var 1))) (v := e) rfl v0
    (Mem.Own.of_block_eq (lo0 b blt) own) (by rw [lo0 b blt]; show o + 0 + 8 ≤ _; omega) (rvalue_use v1.operand) adm
  have I1 := I0.store (p := .ptr b o 0) (n := 8) hs1 (by simp) (Flow.inside_ptr 8 rfl rfl (by omega) (by omega))
    ⟨_, _, _, rfl⟩
  have st2 := step_ret_none' (P := P) (o := orc) (k := k) (more := []) (m := m1) (fr := F __wrap_iterFn L 0 1) rfl
  obtain ⟨kO, freshO, deadO, nextO⟩ := I1.release (fr := F __wrap_iterFn L 0 1) rfl
  have R : Reach P orc (__wrap_iterFn.call m [.ptr b o 0, e] k)
      { mem := m1.release (F __wrap_iterFn L 0 1), made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc]; exact (Reach.one st1).step st2
  exact R.done (r := .ret none) ⟨rfl, rfl⟩
    ⟨by show (m1.release (F __wrap_iterFn L 0 1)).read _ _ = _
        rw [read_of_block_eq (release_low (m := m1) (fr := F __wrap_iterFn L 0 1) I1.above blt)]; simpa using rd1,
      ⟨kO.single, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kO.owned b blt id own).root o, freshO, nextO, deadO⟩⟩

/-- The pointer past `n` entries from `e`: null when `e` is, with `n` 0. -/
def EndsAt (m : Mem) (e : Value) (n : Nat) : Prop :=
  (e = .null ∧ n = 0) ∨ ∃ eb eo, e = .ptr eb eo 0 ∧ m.Own eb ∧ eo + 8 * n ≤ (m.blocks eb).size

theorem EndsAt.offset {m : Mem} {e : Value} {n : Nat} (h : EndsAt m e n) :
    m.offset e (n : Int) 8 = .ok (e.shift (8 * n)) := by
  rcases h with ⟨rfl, rfl⟩ | ⟨eb, eo, rfl, ow, sz⟩
  · rfl
  · rw [offset_scaled n 8 ow.1 (by omega)]; simp only [Value.shift]; congr 2; omega

theorem EndsAt.of_own {m m' : Mem} {e : Value} {n : Nat} (h : EndsAt m e n)
    (own : ∀ b, m.Own b → m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size) : EndsAt m' e n := by
  rcases h with h | ⟨eb, eo, rfl, ow, sz⟩
  · exact Or.inl h
  · exact Or.inr ⟨eb, eo, rfl, (own eb ow).1, by rw [(own eb ow).2]; exact sz⟩

theorem EndsAt.lo {m m' : Mem} {e : Value} {n : Nat} (h : EndsAt m e n)
    (lo : ∀ eb eo, e = .ptr eb eo 0 → m'.blocks eb = m.blocks eb) : EndsAt m' e n := by
  rcases h with h | ⟨eb, eo, rfl, ow, sz⟩
  · exact Or.inl h
  · exact Or.inr ⟨eb, eo, rfl, Mem.Own.of_block_eq (lo eb eo rfl) ow, by rw [lo eb eo rfl]; exact sz⟩

theorem EndsAt.admits {m : Mem} {e : Value} {n : Nat} (h : EndsAt m e n) (k : Nat) :
    MemTy.ptr.admits (e.shift k) = true := by
  rcases h with ⟨rfl, -⟩ | ⟨eb, eo, rfl, -, -⟩ <;> rfl

/-- What `span<const Entry>::end()` needs: the result's place, 8 bytes of a block reached only through
its root, and `this`, a span in a block reached only through its root, of `n` entries from `e`. -/
def SpanEndPre (rb ro sb so : Nat) (e : Value) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb ro 0, .ptr sb so 0] ∧ m.Own rb ∧ ro + 8 ≤ (m.blocks rb).size ∧ m.Own sb ∧
    m.read (.ptr sb so 0) .ptr = some e ∧ m.read (.ptr sb (so + 8) 0) u64 = some (.int n) ∧ EndsAt m e n

/-- It constructs at the result's place the `__wrap_iter` past the last entry, and writes nothing else. -/
def SpanEndPost (rb ro : Nat) (e : Value) (n : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read (.ptr rb ro 0) .ptr = some (e.shift (8 * n)) ∧ Writes m m' (.ptr rb ro 0) 8
  | _, _ => False

set_option maxHeartbeats 1600000 in
theorem spanEnd_correct (P : Program)
    (found_data : P.find dataFn_3.name = some dataFn_3) (spec_data : ∀ b o e, Triple P dataFn_3 (FieldPre b o e) (RetPost e))
    (found_size : P.find sizeFn_5.name = some sizeFn_5)
    (spec_size : ∀ r n, Triple P sizeFn_5 (SpanSizePre r n) (ViewSizePost n))
    (found_wrap : P.find __wrap_iterFn.name = some __wrap_iterFn)
    (spec_wrap : ∀ b o e, Triple P __wrap_iterFn (WrapPre b o e) (WrapPost b o e))
    (rb ro sb so : Nat) (e : Value) (n : Nat) :
    Triple P endFn_2 (SpanEndPre rb ro sb so e n) (SpanEndPost rb ro e n) := by
  intro orc m vs k ⟨fresh, hvs, own_r, fit, own_s, rde, rdn, ends⟩
  subst hvs
  have acc : endFn_2.accepts [.ptr rb ro 0, .ptr sb so 0] = true := by simp [Func.accepts, endFn_2, MemTy.admits]
  have rlt := own_lt own_r fresh
  have slt := own_lt own_s fresh
  have hn : n < 2 ^ 64 := by
    have := u64_lt rdn; omega
  let L := (entry endFn_2 m).locals
  let mE := (m.allocLocals endFn_2.locals [.ptr rb ro 0, .ptr sb so 0]).1
  have nE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have lo0 : Lo m.next m mE := fun c lt => enter_low lt
  have I0 : Inv [(.ptr rb ro 0, 8)] (fun _ => False) m mE L := Inv.enter fresh
  have v0 : Val mE (F endFn_2 L 0 0) 0 (m.next + 0) .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val mE (F endFn_2 L 0 0) 1 (m.next + 1) .ptr (.ptr sb so 0) := enter_param rfl rfl
  have loc : ∀ x, x < 5 → L[x]? = some (m.next + x) := fun x hx => by
    simp only [L, entry]; rw [List.getElem?_range' (by simp [endFn_2]; omega)]; simp
  -- `live 2`; `data()` into it.
  obtain ⟨m1, st1, s2, I1, n1, e1, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := endFn_2) (b := 0) (i := 0) (x := 2)
    (ty := .ptr) I0 rfl (loc 2 (by decide)) rfl
  generalize hL1 : L.set 2 mE.next = L1 at st1 s2 I1
  have k1 : ∀ y, y ≠ 2 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have ko1 : KO m.next m m1 := KeepsOut.of_eq fun c lt => (e1 c (by omega) (by omega)).trans (lo0 c lt)
  obtain ⟨m2, k2, R2, v2, I2, KO2, nx2⟩ := call_val (P := P) (o := orc) (k := k) I1 s2 (by omega) (by omega) rfl
    (Flow.operands_cons (vmv v1 (k1 1 (by decide)) (e1 _ (by omega) (by omega))).operand Flow.operands_nil)
    found_data (spec_data sb so e)
    ⟨I1.fresh, rfl, (ko_own ko1 slt own_s).1, by rw [ko1.read sb so 0 _ slt id (by simp)]; exact rde, ends.admits 0 |>
      fun h => by simpa [shift_zero] using h⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some w => obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (by simpa [shift_zero] using ends.admits 0)
  have ko2 : KO m.next m1 m2 := KeepsOut.of_all (Flow.kclean KO2 (fun b lt e => by omega) (by omega))
  -- `live 3`; `size()` into it.
  obtain ⟨m3, st3, s3, I3, n3, e3, -⟩ := live_val (P := P) (o := orc) (k := k2) (fn := endFn_2) (b := 0) (i := 2) (x := 3)
    (ty := u64) I2 rfl (by rw [k1 3 (by decide)]; exact loc 3 (by decide)) rfl
  generalize hL3 : L1.set 3 m2.next = L3 at st3 s3 I3
  have k3 : ∀ y, y ≠ 3 → L3[y]? = L1[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have hn2 := I2.next
  have ko3 : KO m.next m m3 := ko1.trans (ko2.trans (KeepsOut.of_eq fun c lt => e3 c (by omega) (by omega)))
  have v13 : Val m3 (F endFn_2 L3 0 3) 1 (m.next + 1) .ptr (.ptr sb so 0) :=
    vmv (Flow.vmvO (b' := 0) (i' := 2) (vmv v1 (L' := L1) (b' := 0) (i' := 1) (k1 1 (by decide))
      (e1 _ (by omega) (by omega))) rfl KO2 (by omega) (by omega)) (k3 1 (by decide)) (e3 _ (by omega) (by omega))
  obtain ⟨m4, k4, R4, v3, I4, KO4, nx4⟩ := call_val (P := P) (o := orc) (k := k2) I3 s3 (by omega) (by omega) rfl
    (Flow.operands_cons v13.operand Flow.operands_nil) found_size (spec_size (.ptr sb so 0) n)
    ⟨I3.fresh, rfl, (ko_own ko3 slt own_s).1.root.canRead so,
      by show m3.read (.ptr sb (so + 8) 0) u64 = _; rw [ko3.read sb _ 0 _ slt id (by simp)]; exact rdn⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some w => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (Flow.holds64 hn)
  have hn3 := I3.next
  have ko4 : KO m.next m m4 := ko3.trans (KeepsOut.of_all (Flow.kclean KO4 (fun b lt e => by omega) (by omega)))
  have v24 : Val m4 (F endFn_2 L3 0 4) 2 mE.next .ptr e :=
    Flow.vmvO (vmv v2 (L' := L3) (b' := 0) (i' := 3) (k3 2 (by decide)) (e3 _ (by omega) (by omega))) rfl KO4
      (by omega) (by omega)
  have ends4 : EndsAt m4 e n := ends.of_own fun b ow => by
    have := own_lt ow fresh; exact ko_own ko4 this ow
  have elt : ∀ eb eo, e = .ptr eb eo 0 → eb < m.next := fun eb eo h => by
    rcases ends with ⟨h', -⟩ | ⟨eb', eo', h', ow, -⟩
    · rw [h'] at h; cases h
    · rw [h'] at h; cases h; exact own_lt ow fresh
  -- `live 4`; `data + size` into it.
  obtain ⟨m5, R5, v4, I5, n5, e5⟩ := live_assign (P := P) (o := orc) (k := k4) (fn := endFn_2) (b := 0) (i := 4) (x := 4)
    (ty := .ptr) (rv := .offset (.copy (.var 2)) (.copy (.var 3)) 8) (v := e.shift (8 * n)) I4 rfl
    (by rw [k3 4 (by decide), k1 4 (by decide)]; exact loc 4 (by decide)) rfl rfl
    (fun m' e' => rvalue_offset'
      (vmv (L' := L3.set 4 m4.next) (b' := 0) (i' := 5) v24 (List.getElem?_set_ne (by decide)) (e' _ (by omega) (by omega))).operand
      (vmv (L' := L3.set 4 m4.next) (b' := 0) (i' := 5) v3 (List.getElem?_set_ne (by decide)) (e' _ (by omega) (by omega))).int
      (ends4.lo fun eb eo h => e' eb (by have := elt eb eo h; omega) (by have := elt eb eo h; omega)).offset)
    (ends.admits _)
  generalize hL5 : L3.set 4 m4.next = L5 at R5 v4 I5
  have k5 : ∀ y, y ≠ 4 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have hn4 := I4.next
  have ko5 : KO m.next m m5 := ko4.trans (KeepsOut.of_eq fun c lt => e5 c (by omega) (by omega))
  have v05 : Val m5 (F endFn_2 L5 0 6) 0 (m.next + 0) .ptr (.ptr rb ro 0) := by
    have a1 := vmv v0 (L' := L1) (b' := 0) (i' := 1) (k1 0 (by decide)) (e1 _ (by omega) (by omega))
    have a2 := Flow.vmvO (b' := 0) (i' := 2) a1 rfl KO2 (by omega) (by omega)
    have a3 := vmv a2 (L' := L3) (b' := 0) (i' := 3) (k3 0 (by decide)) (e3 _ (by omega) (by omega))
    have a4 := Flow.vmvO (b' := 0) (i' := 4) a3 rfl KO4 (by omega) (by omega)
    exact vmv a4 (k5 0 (by decide)) (e5 _ (by omega) (by omega))
  -- `__wrap_iter(data + size)` into the result.
  have or5 := ko_own ko5 rlt own_r
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := St m5 k4 (F endFn_2 L5 0 6))
    (spec_wrap rb ro (e.shift (8 * n))) rfl rfl rfl
    (Flow.operands_cons v05.operand (Flow.operands_cons v4.operand Flow.operands_nil)) found_wrap
    ⟨I5.fresh, rfl, or5.1, by rw [or5.2]; exact fit, ends.admits _⟩
  cases r6 with
  | trap => exact hp6.elim
  | unwind _ => exact hp6.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp6.elim
  | none =>
  obtain ⟨rd6, W6⟩ := hp6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have I6 := I5.call' (KeepsOut.of_keeps (W6.keeps.mono I5.next) ⟨8, by simp, Nat.le_refl _⟩)
    (fun b lt d => W6.keeps.dead b lt d) W6.dead W6.fresh W6.next
  have st7 := step_ret_none' (P := P) (o := orc) (k := k6) (more := []) (m := m6) (fr := F endFn_2 L5 0 7) rfl
  obtain ⟨kO, freshO, deadO, nextO⟩ := I6.release (fr := F endFn_2 L5 0 7) rfl
  have R : Reach P orc (endFn_2.call m [.ptr rb ro 0, .ptr sb so 0] k)
      { mem := m6.release (F endFn_2 L5 0 7), made := k6, stack := [], status := .ret none } := by
    rw [enter_call k acc]
    exact (Reach.one st1).trans R2 |>.step st3 |>.trans R4 |>.trans R5
      |>.trans (Flow.Reach.step ⟨n6, hs6⟩ (step_resume rfl)) |>.step st7
  exact R.done (r := .ret none) ⟨rfl, rfl⟩
    ⟨by show (m6.release (F endFn_2 L5 0 7)).read _ _ = _
        rw [read_of_block_eq (release_low (m := m6) (fr := F endFn_2 L5 0 7) I6.above rlt)]; exact rd6,
      ⟨kO.single, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kO.owned rb rlt id own_r).root ro, freshO, nextO, deadO⟩⟩

/-! ## `Iterator::operator++()` -/

/-- `*(r + off) = rv` into a block reached only through its root, from any frame (as `Flow.assign_at`). -/
theorem assign_at_fr {P : Program} {o : Oracle} {k : Nat} {m : Mem} {fr : Frame} {ty : MemTy} {rv : Rvalue}
    {v : Value} {r br bo ob off : Nat}
    (hs : fr.stmt? = some (.assign (.«at» r off ty) rv)) (hr' : Val m fr r br .ptr (.ptr bo ob 0))
    (ow : m.Own bo) (fits : ob + off + ty.width ≤ (m.blocks bo).size)
    (hr : m.rvalue fr rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m', made := k, stack := [fr.next], status := .running } ∧
      m.store (.ptr bo (ob + off) 0) ty v = .ok m' ∧ m'.read (.ptr bo (ob + off) 0) ty = some v ∧ m'.Own bo ∧
      (∀ c, c ≠ bo → m'.blocks c = m.blocks c) := by
  obtain ⟨m', hs', ow', rd, -, -, oth⟩ := store_own (off := ob + off) ow fits adm
  have hoff : m.offset (.ptr bo ob 0) off 1 = .ok (.ptr bo (ob + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  exact ⟨m', step_stmt hs (by simp) (exec_assign hr (write_at hr'.loc hr'.own hr'.read hoff hs')), hs', rd, ow', oth⟩

/-- What `operator++` needs: `this`, an iterator, 16 bytes reached only through its root, apart from the
`Map`'s control bytes (the global's or its storage's), at a position of the `Map` at `off` in `pb`. -/
def IncPre (ib io pb off g : Nat) (st : MapState) (p : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr ib io 0] ∧ m.Own ib ∧ io + 16 ≤ (m.blocks ib).size ∧ MapAt m pb off g st ∧
    MapIterAt m ib io pb off p ∧ st.map.Pos p ∧ ib ≠ g ∧ ∀ hb, Storage m pb off hb → ib ≠ hb

/-- At the sentinel, where the model's `next` traps, it traps. Else it returns `this`, the iterator at
`next p` of the table the `Map` held, and writes nothing but the iterator's 16 bytes. -/
def IncPost (ib io pb off : Nat) (st : MapState) (p : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .ptr ib io 0 ∧
      ∃ cb ep q, m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr cb 0 0) ∧ m.read (.ptr pb (off + 16) 0) .ptr = some ep ∧
        st.map.next p = .ok q ∧ IterAt m' ib io cb ep q ∧ Writes m m' (.ptr ib io 0) 16
  | .trap, m' => st.map.next p = .trap ∧ KeepsAll m.next m m'
  | _, _ => False

/-- The `Map`'s control bytes are the global's or its storage's. -/
theorem ctrl_apart {m : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) {cb x : Nat}
    (hc : m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr cb 0 0)) (ng : x ≠ g)
    (nh : ∀ hb, Storage m pb off hb → x ≠ hb) : x ≠ cb := by
  rcases h.storage with ⟨-, -, rc, -⟩ | ⟨h7, -, -, hb, -, -, rc, -, -⟩
  · rw [hc] at rc; cases rc; exact ng
  · rw [hc] at rc; cases rc; exact nh cb ⟨⟨st.map.mask, h.mask, by omega⟩, hc⟩

set_option maxHeartbeats 1600000 in
/-- **`operator++`**: a trap at the sentinel; else the iterator at `next p`. -/
theorem inc_correct (P : Program) (found_skip : P.find skipFn.name = some skipFn)
    (spec_skip : ∀ ib io cb ep s q, Triple P skipFn (SkipPre ib io cb ep s q) (SkipPost ib io cb ep s q))
    (ib io pb off g : Nat) (st : MapState) (p : Nat) :
    Triple P operator__Fn (IncPre ib io pb off g st p) (IncPost ib io pb off st p) := by
  intro o m vs k ⟨fresh, hvs, own_i, fit, hmap, ⟨cb, ep, hc, he, ri, re⟩, pos, ng, nh⟩
  subst hvs
  have T := mapTable hmap hc he
  have ne := ctrl_apart hmap hc ng nh
  have pm : p ≤ st.map.mask := by rcases pos with e | ⟨lt, -⟩ <;> omega
  have rc : m.read (.ptr cb p 0) i8 = some (.int (ctrlByte (st.map.control p))) := by
    have := T.ctrl p (by omega); rwa [Nat.zero_add] at this
  have acc : operator__Fn.accepts [.ptr ib io 0] = true := by simp [Func.accepts, operator__Fn, MemTy.admits]
  obtain ⟨m1, fr1, R1, F1, hf, hb, hi, v0, -⟩ := deref_head P operator__Fn (Or.inl rfl) rfl
    (T.bits p (by omega)) o m k fresh own_i T.own ri rc acc
  have ilt := own_lt own_i fresh
  have clt := own_lt T.own fresh
  by_cases e : st.map.control p = .sentinel
  · rw [ite_eq_right (by simpa using e)] at hb
    exact (R1.trans (Reach.one (step_trap' (r := "telar check: *control_ != Group::sentinel")
      (by simp [Frame.term?, hf, hb, hi, operator__Fn])))).done (r := .trap)
      ⟨by simp, rfl⟩ ⟨by simp [TbcDs.MapM.next, e], KeepsAll.of_blocks F1.low⟩
  · rw [ite_eq_left e] at hb
    obtain ⟨hp, hfull⟩ : p < st.map.mask ∧ (st.map.control p).isFull = true := by
      rcases pos with h | h
      · subst h; exact absurd T.inv.2.1 e
      · exact h
    rcases T.ents with ⟨-, z⟩ | ⟨eb, eo, rfl, owe, sze⟩
    · omega
    have elt := own_lt owe fresh
    have I1 : Inv [(.ptr ib io 0, 16)] (fun _ => False) m m1 fr1.locals := F1.inv.weaken (by simp) (fun _ h => h)
    have oi1 : m1.Own ib := Mem.Own.of_block_eq (F1.low ib ilt) own_i
    -- `++control_`.
    obtain ⟨m2, st2, hs2, rd2, own2, oth2⟩ := assign_at_fr (P := P) (o := o) (k := k) (fr := fr1) (r := 0) (off := 0)
      (ty := .ptr) (rv := .offset (.copy (.«at» 0 0 .ptr)) (.const 1) 1) (v := .ptr cb (p + 1) 0)
      (by simp [Frame.stmt?, hf, hb, hi, operator__Fn]) v0 oi1
      (by rw [F1.low ib ilt]; show io + 0 + 8 ≤ _; omega)
      (rvalue_offset' (op_at v0 oi1 (by rw [Nat.add_zero, read_of_block_eq (F1.low ib ilt)]; exact ri)) (int_const 1)
        (offset_in 1 (Mem.Own.of_block_eq (F1.low cb clt) T.own).1 (by rw [F1.low cb clt]; have := T.size; omega))) rfl
    have I2 := I1.store (p := .ptr ib io 0) (n := 16) hs2 (by simp) (Flow.inside_ptr 8 rfl rfl (by omega) (by omega))
      ⟨_, _, _, rfl⟩
    have hn1 := F1.inv.next
    have ks2 : Keeps m1.next m1 m2 (.ptr ib io 0) 16 := Keeps.of_store hs2
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by show io + 0 + 8 ≤ io + 16; omega⟩)
      ⟨_, _, _, rfl⟩
    have v02 : Val m2 fr1.next 0 m.next .ptr (.ptr ib io 0) :=
      (v0.of_block_eq (oth2 _ (by omega))).retarget rfl rfl
    have rd2' : m2.read (.ptr ib (io + 8) 0) .ptr = some (.ptr eb (eo + 8 * p) 0) := by
      rw [read_store_disjoint hs2 (fun _ _ _ _ _ e e' => by cases e; cases e'; right; show io + 0 + 8 ≤ io + 8; omega),
        read_of_block_eq (F1.low ib ilt)]; exact re
    have owe2 : m2.Own eb := ks2.own eb (by omega) (Mem.Own.of_block_eq (F1.low eb elt) owe)
    have sze2 : (m2.blocks eb).size = (m.blocks eb).size := by
      rw [(ks2.root eb _ (by omega) (Mem.Own.of_block_eq (F1.low eb elt) owe).root).2.1, F1.low eb elt]
    -- `++entry_`.
    obtain ⟨m3, st3, hs3, rd3, own3, oth3⟩ := assign_at_fr (P := P) (o := o) (k := k) (fr := fr1.next) (r := 0)
      (off := 8) (ty := .ptr) (rv := .offset (.copy (.«at» 0 8 .ptr)) (.const 1) 8)
      (v := .ptr eb (eo + 8 * p + 1 * 8) 0)
      (by simp [Frame.stmt?, hf, hb, hi, operator__Fn]) v02 own2
      (by rw [(ks2.root ib _ (by omega) oi1.root).2.1, F1.low ib ilt]; show io + 8 + 8 ≤ _; omega)
      (rvalue_offset' (op_at v02 own2 rd2') (int_const 1) (offset_scaled 1 8 owe2.1 (by rw [sze2]; omega))) rfl
    have I3 := I2.store (p := .ptr ib io 0) (n := 16) hs3 (by simp) (Flow.inside_ptr 8 rfl rfl (by omega) (by omega))
      ⟨_, _, _, rfl⟩
    have ks3 : Keeps m2.next m2 m3 (.ptr ib io 0) 16 := Keeps.of_store hs3
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by show io + 8 + 8 ≤ io + 16; omega⟩)
      ⟨_, _, _, rfl⟩
    have n2 : m2.next = m1.next := by obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok hs2; rfl
    have n3 : m3.next = m2.next := by obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok hs3; rfl
    have v03 : Val m3 fr1.next.next 0 m.next .ptr (.ptr ib io 0) :=
      (v02.of_block_eq (oth3 _ (by omega))).retarget rfl rfl
    have it3 : IterAt m3 ib io cb (.ptr eb eo 0) (p + 1) := by
      refine ⟨?_, by rw [rd3, show eo + 8 * p + 1 * 8 = eo + 8 * (p + 1) by omega]; rfl⟩
      rw [read_store_disjoint hs3 (fun _ _ _ _ _ e e' => by cases e; cases e'; left; show io + 8 ≤ io + 8; omega)]
      simpa using rd2
    have fit3 : io + 16 ≤ (m3.blocks ib).size := by
      rw [(ks3.root ib _ (by omega) own2.root).2.1, (ks2.root ib _ (by omega) oi1.root).2.1, F1.low ib ilt]; exact fit
    -- `skip()`.
    obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := o) (s := ⟨m3, k, [fr1.next.next], .running⟩) (dest := none) (g := skipFn.name)
      (args := [.copy (.var 0)]) (spec_skip ib io cb (.ptr eb eo 0) st.map (p + 1)) rfl rfl
      (by simp [Frame.stmt?, hf, hb, hi, operator__Fn, skipFn]) (Flow.operands_cons v03.operand Flow.operands_nil) found_skip
      ⟨I3.fresh, rfl, own3, fit3, ne, T.keepsOut fresh ne I3.keeps, it3, by omega⟩
    cases r4 with
    | trap => exact hp4.elim
    | unwind _ => exact hp4.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp4.elim
    | none =>
    obtain ⟨it4, W4⟩ := hp4
    obtain ⟨k4, hs4⟩ := ha4.ret_ex
    have I4 := I3.call' (KeepsOut.of_keeps (W4.keeps.mono I3.next) ⟨16, by simp, Nat.le_refl _⟩)
      (fun b lt d => W4.keeps.dead b lt d) W4.dead W4.fresh W4.next
    have v04 : Val m4 fr1.next.next.next 0 m.next .ptr (.ptr ib io 0) :=
      ((v03.of_keeps W4.keeps (by have := F1.inv.below _ (List.mem_of_getElem? v0.loc.1); show m.next < m3.next; omega)
        fun _ _ _ e => by cases e; exact Nat.ne_of_gt ilt).retarget rfl rfl)
    have st5 := step_ret' (P := P) (o := o) (k := k4) (more := []) (fr := fr1.next.next.next)
      (op := .copy (.var 0)) (by simp [Frame.term?, hf, hb, hi, operator__Fn]) v04.operand
    obtain ⟨kO, freshO, deadO, nextO⟩ := I4.release (fr := fr1.next.next.next) rfl
    have R : Reach P o (operator__Fn.call m [.ptr ib io 0] k)
        { mem := m4.release fr1.next.next.next, made := k4, stack := [], status := .ret (some (.ptr ib io 0)) } :=
      R1.trans (Reach.one st2) |>.trans (Reach.one st3) |>.trans ⟨n4, hs4⟩ |>.trans
        (Reach.one (step_resume (g := skipFn.name) (args := [.copy (.var 0)])
          (by simp [Frame.stmt?, hf, hb, hi, operator__Fn, skipFn]))) |>.trans (Reach.one st5)
    refine R.done (r := .ret (some (.ptr ib io 0))) ⟨rfl, rfl⟩ ⟨rfl, cb, .ptr eb eo 0, st.map.skip (p + 1), hc, he,
      TbcDs.MapM.next_full hfull, ?_, kO.single,
      TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kO.owned ib ilt id own_i).root io, freshO, nextO, deadO⟩
    exact it4.lo (fun c lt => release_low (m := m4) (fr := fr1.next.next.next) I4.above lt) ilt

/-! ## `Map::end()` -/

/-- A call without a destination of a function that writes the `n` bytes at `p` and leaves `Q`. -/
theorem call_w {P : Program} {o : Oracle} {k : Nat} {fn f : Func} {rs : List (Value × Nat)} {own : Nat → Prop}
    {m0 m : Mem} {L : List Nat} {b i : Nat} {g : String} {args : List Operand} {vs : List Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop} {p : Value} {n : Nat}
    {Q : Mem → Prop} (I : Inv rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call none g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hpre : pre m vs)
    (hpost : ∀ r m', post m vs r m' → r = .ret none ∧ Writes m m' p n ∧ Q m')
    (hk : ∀ m', Writes m m' p n → KeepsOut m0.next m m' rs own) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ Q m' ∧ Writes m m' p n ∧
      Inv rs own m0 m' L := by
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hpre
  obtain ⟨rfl, W, q⟩ := hpost _ _ hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  exact ⟨m2, k2, Flow.Reach.step ⟨n2, hs2⟩ (step_resume hs), q, W,
    I.call' (hk m2 W) (fun b lt d => W.keeps.dead b lt d) W.dead W.fresh W.next⟩

/-- What a call that writes a local object of the frame, from `m0.next` on, keeps below it. -/
theorem keeps_local {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {c n : Nat}
    (W : Writes m m' (.ptr c 0 0) n) (le : N ≤ m.next) (hc : N ≤ c) : KeepsOut N m m' rs own :=
  KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (W.keeps.mono le) fun _ _ _ e => by cases e; omega

/-- It constructs at the result's place the iterator at position `mask`, the sentinel, where `end()`
points: `control_` at `controlView()[mask_]`, `entry_` at the end of the entries. The `Map` is as it
was, and nothing but the result's 16 bytes changes. It neither traps nor throws. -/
def EndPost (rb ro pb off g : Nat) (st : MapState) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => MapAt m' pb off g st ∧ MapIterAt m' rb ro pb off st.map.mask ∧ Writes m m' (.ptr rb ro 0) 16
  | _, _ => False

set_option maxHeartbeats 4000000 in
/-- **`end()`**: the iterator at the sentinel. -/
theorem end_correct (P : Program)
    (found_cv : P.find controlViewFn.name = some controlViewFn)
    (spec_cv : ∀ r pb off p M, Triple P controlViewFn (FieldViewPre 8 (· + 8) r pb off p M) (FieldViewPost (· + 8) r p M))
    (found_ix : P.find operator__Fn_3.name = some operator__Fn_3)
    (spec_ix : ∀ r b o tg n i, Triple P operator__Fn_3 (IndexPre 1 r b o tg n i) (IndexPost 1 b o tg n i))
    (found_ev : P.find entriesViewFn.name = some entriesViewFn)
    (spec_ev : ∀ r pb off p M, Triple P entriesViewFn (FieldViewPre 16 id r pb off p M) (FieldViewPost id r p M))
    (found_se : P.find endFn_2.name = some endFn_2)
    (spec_se : ∀ rb ro sb so e n, Triple P endFn_2 (SpanEndPre rb ro sb so e n) (SpanEndPost rb ro e n))
    (found_ta : P.find to_addressFn.name = some to_addressFn)
    (spec_ta : ∀ b o e, Triple P to_addressFn (FieldPre b o e) (RetPost e))
    (found_ct : P.find IteratorFn.name = some IteratorFn)
    (spec_ct : ∀ ib io cb ep s q, Triple P IteratorFn (CtorPre ib io cb ep s q) (SkipPost ib io cb ep s q))
    (rb ro pb off g : Nat) (st : MapState) :
    Triple P endFn (BeginPre rb ro pb off g st) (EndPost rb ro pb off g st) := by
  intro o m vs k ⟨fresh, hvs, hmap, own_r, fit, npb, ng, nh⟩
  subst hvs
  obtain ⟨cb, ep, Tb⟩ := hmap.locTbl
  have T := mapTable hmap Tb.ctrlp Tb.entp
  have ncb := ctrl_apart hmap Tb.ctrlp ng nh
  have rlt := own_lt own_r fresh
  have plt := own_lt hmap.own fresh
  have clt := own_lt T.own fresh
  have hM : st.map.mask < 2 ^ 60 := hmap.locMaskLt
  have acc : endFn.accepts [.ptr rb ro 0, .ptr pb off 0] = true := by simp [Func.accepts, endFn, MemTy.admits]
  let L := (entry endFn m).locals
  let mE := (m.allocLocals endFn.locals [.ptr rb ro 0, .ptr pb off 0]).1
  have nE : mE.next = m.next + 10 := by rw [enter_next]; rfl
  have I0 : Inv [(.ptr rb ro 0, 16)] (fun _ => False) m mE L := Inv.enter fresh
  have v0 : Val mE (F endFn L 0 0) 0 (m.next + 0) .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val mE (F endFn L 0 0) 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have loc : ∀ x, x < 10 → L[x]? = some (m.next + x) := fun x hx => by
    simp only [L, entry]; rw [List.getElem?_range' (by simp [endFn]; omega)]; simp
  -- What every memory of the run keeps of the `Map`, the control bytes and the entries.
  have rdI : ∀ {m' : Mem} {L' : List Nat}, Inv [(.ptr rb ro 0, 16)] (fun _ => False) m m' L' → ∀ b o' ty, b < m.next →
      b ≠ rb → m'.read (.ptr b o' 0) ty = m.read (.ptr b o' 0) ty := fun I' b o' ty lt ne =>
    I'.keeps.read b o' 0 ty lt id (by
      intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact Or.inl ne)
  have ownI : ∀ {m' : Mem} {L' : List Nat}, Inv [(.ptr rb ro 0, 16)] (fun _ => False) m m' L' → ∀ b, b < m.next →
      m.Own b → m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size := fun I' b lt ow =>
    ⟨I'.keeps.owned b lt id ow, (I'.keeps.root b _ lt id ow.root).2.1⟩
  -- `live 2`, the control bytes' span; `live 3`, `&span`.
  obtain ⟨m1, st1, own21, size21, I1, n1, e1⟩ := live_obj (P := P) (o := o) (k := k) (fn := endFn) (b := 0) (i := 0)
    (x := 2) I0 rfl (loc 2 (by decide)) rfl
  generalize hL1 : L.set 2 mE.next = L1 at st1 I1
  have k1 : ∀ y, y ≠ 2 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l12 : L1[2]? = some mE.next := by
    rw [← hL1]; exact List.getElem?_set_self (by simp [L, entry, endFn])
  obtain ⟨m2, R2, v3, I2, n2, e2⟩ := live_assign (P := P) (o := o) (k := k) (fn := endFn) (b := 0) (i := 1) (x := 3)
    (ty := .ptr) (rv := .use (.addr 2)) (v := .ptr mE.next 0 0) I1 rfl (by rw [k1 3 (by decide)]; exact loc 3 (by decide))
    rfl rfl
    (fun m' _ => by
      have : (L1.set 3 m1.next)[2]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l12]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 3 m1.next = L2 at R2 v3 I2
  have k2 : ∀ y, y ≠ 3 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have K2 : KeepsOut (m.next + 2) mE m2 [] (fun _ => False) :=
    KeepsOut.of_eq fun c lt => (e2 c (by omega) (by omega)).trans (e1 c (by omega) (by omega))
  have ow2 : m2.Own mE.next := Mem.Own.of_block_eq (e2 _ (by omega) (by omega)) own21
  have sz2 : (m2.blocks mE.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size21
  have v12 : Val m2 (F endFn L2 0 3) 1 (m.next + 1) .ptr (.ptr pb off 0) :=
    Flow.vmvO v1 (by rw [k2 1 (by decide), k1 1 (by decide)]) K2 (by omega) id
  have op2 := ownI I2 pb plt hmap.own
  -- `controlView()` into the span.
  obtain ⟨m3, k3, R3, ⟨rc3, rn3⟩, W3, I3⟩ := call_w (P := P) (o := o) (k := k) (fn := endFn) (b := 0) (i := 3)
    (Q := fun m' => m'.read (.ptr mE.next 0 0) .ptr = some (.ptr cb 0 0) ∧
      m'.read ((Value.ptr mE.next 0 0).shift 8) u64 = some (.int (st.map.mask + 8))) I2 rfl
    (Flow.operands_cons v3.operand (Flow.operands_cons v12.operand Flow.operands_nil)) found_cv
    (spec_cv (.ptr mE.next 0 0) pb off (.ptr cb 0 0) st.map.mask)
    ⟨I2.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ow2.root 0, fun _ _ _ e => by cases e; rw [sz2]; decide,
      op2.1, by rw [op2.2]; exact hmap.fits, by rw [rdI I2 _ _ _ plt (Ne.symm npb)]; exact Tb.ctrlp,
      by rw [rdI I2 _ _ _ plt (Ne.symm npb)]; exact hmap.mask, by show st.map.mask + 8 < 2 ^ 64; omega,
      Or.inr ⟨cb, 0, rfl, ((ownI I2 cb clt T.own).1).1⟩, fun _ _ _ e => by cases e; omega⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => obtain ⟨a, b, W⟩ := hp; exact ⟨rfl, W, a, b⟩
        | some _ => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (fun m' W => keeps_local W I2.next (by omega))
  have hn2 := I2.next
  have K3 : KeepsOut (m.next + 2) mE m3 [] (fun _ => False) := K2.trans (keeps_local W3 (by omega) (by omega))
  have mvW3 : ∀ {y c ty v}, Val m2 (F endFn L2 0 3) y c ty v → c < m2.next → c ≠ mE.next →
      Val m3 (F endFn L2 0 4) y c ty v := fun h lt ne =>
    (h.of_keeps W3.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have hn3 := W3.next
  -- `live 4`; `span[mask_]` into it.
  obtain ⟨m4, st4, s4, I4, n4, e4, -⟩ := live_val (P := P) (o := o) (k := k3) (fn := endFn) (b := 0) (i := 4) (x := 4)
    (ty := .ptr) I3 rfl (by rw [k2 4 (by decide), k1 4 (by decide)]; exact loc 4 (by decide)) rfl
  generalize hL4 : L2.set 4 m3.next = L4 at st4 s4 I4
  have k4 : ∀ y, y ≠ 4 → L4[y]? = L2[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have K4 : KeepsOut (m.next + 2) mE m4 [] (fun _ => False) :=
    K3.trans (KeepsOut.of_eq fun c lt => e4 c (by omega) (by omega))
  have v34 : Val m4 (F endFn L4 0 5) 3 m1.next .ptr (.ptr mE.next 0 0) :=
    vmv (mvW3 v3 (by omega) (by omega)) (k4 3 (by decide)) (e4 _ (by omega) (by omega))
  have v14 : Val m4 (F endFn L4 0 5) 1 (m.next + 1) .ptr (.ptr pb off 0) :=
    Flow.vmvO v1 (by rw [k4 1 (by decide), k2 1 (by decide), k1 1 (by decide)]) K4 (by omega) id
  have op4 := ownI I4 pb plt hmap.own
  have oc4 := ownI I4 cb clt T.own
  have ow4 : m4.Own mE.next :=
    Mem.Own.of_block_eq (e4 _ (by omega) (by omega)) (W3.keeps.own _ (by omega) ow2)
  obtain ⟨m5, k5, R5, v4, I5, KO5, nx5⟩ := call_val (P := P) (o := o) (k := k3) (U := .ptr cb st.map.mask 0) I4 s4
    (by omega) (by omega) rfl
    (Flow.operands_cons v34.operand (Flow.operands_cons (op_at v14 op4.1
      (by rw [rdI I4 _ _ _ plt (Ne.symm npb)]; exact hmap.mask)) Flow.operands_nil))
    found_ix (spec_ix (.ptr mE.next 0 0) cb 0 0 (st.map.mask + 8) st.map.mask)
    ⟨I4.fresh, rfl, by omega, ow4.root.canRead 0, by rw [read_of_block_eq (e4 _ (by omega) (by omega))]; exact rc3,
      by rw [Mem.read_shift, read_of_block_eq (e4 _ (by omega) (by omega))]; exact rn3, oc4.1.1,
      by rw [oc4.2]; have := T.size; omega⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some w => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨by simp, ld⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim)
    rfl
  have hn4 := I4.next
  have K5 : KeepsOut (m.next + 2) mE m5 [] (fun _ => False) :=
    K4.trans (KeepsOut.of_all (Flow.kclean KO5 (fun b lt e => by omega) (by omega)))
  have hn5 := I5.next
  -- `live 5`, the `__wrap_iter`; `live 6`, `&it`; `live 7`, the entries' span; `live 8`, `&span`.
  obtain ⟨m6, st6, own56, size56, I6, n6, e6⟩ := live_obj (P := P) (o := o) (k := k5) (fn := endFn) (b := 0) (i := 6)
    (x := 5) I5 rfl (by rw [k4 5 (by decide), k2 5 (by decide), k1 5 (by decide)]; exact loc 5 (by decide)) rfl
  generalize hL6 : L4.set 5 m5.next = L6 at st6 I6
  have k6 : ∀ y, y ≠ 5 → L6[y]? = L4[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have l65 : L6[5]? = some m5.next := by
    rw [← hL6]; exact List.getElem?_set_self (by rw [← hL4, ← hL2, ← hL1]; simp [L, entry, endFn])
  obtain ⟨m7, R7, v6, I7, n7, e7⟩ := live_assign (P := P) (o := o) (k := k5) (fn := endFn) (b := 0) (i := 7) (x := 6)
    (ty := .ptr) (rv := .use (.addr 5)) (v := .ptr m5.next 0 0) I6 rfl
    (by rw [k6 6 (by decide), k4 6 (by decide), k2 6 (by decide), k1 6 (by decide)]; exact loc 6 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L6.set 6 m6.next)[5]? = some m5.next := by rw [List.getElem?_set_ne (by decide), l65]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL7 : L6.set 6 m6.next = L7 at R7 v6 I7
  have k7 : ∀ y, y ≠ 6 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m8, st8, own78, size78, I8, n8, e8⟩ := live_obj (P := P) (o := o) (k := k5) (fn := endFn) (b := 0) (i := 9)
    (x := 7) I7 rfl
    (by rw [k7 7 (by decide), k6 7 (by decide), k4 7 (by decide), k2 7 (by decide), k1 7 (by decide)]
        exact loc 7 (by decide)) rfl
  generalize hL8 : L7.set 7 m7.next = L8 at st8 I8
  have k8 : ∀ y, y ≠ 7 → L8[y]? = L7[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
  have l87 : L8[7]? = some m7.next := by
    rw [← hL8]; exact List.getElem?_set_self (by rw [← hL7, ← hL6, ← hL4, ← hL2, ← hL1]; simp [L, entry, endFn])
  obtain ⟨m9, R9, v8, I9, n9, e9⟩ := live_assign (P := P) (o := o) (k := k5) (fn := endFn) (b := 0) (i := 10) (x := 8)
    (ty := .ptr) (rv := .use (.addr 7)) (v := .ptr m7.next 0 0) I8 rfl
    (by rw [k8 8 (by decide), k7 8 (by decide), k6 8 (by decide), k4 8 (by decide), k2 8 (by decide),
          k1 8 (by decide)]
        exact loc 8 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L8.set 8 m8.next)[7]? = some m7.next := by rw [List.getElem?_set_ne (by decide), l87]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL9 : L8.set 8 m8.next = L9 at R9 v8 I9
  have k9 : ∀ y, y ≠ 8 → L9[y]? = L8[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have K9 : KeepsOut (m.next + 2) mE m9 [] (fun _ => False) :=
    K5.trans (KeepsOut.of_eq fun c lt => by
      rw [e9 c (by omega) (by omega), e8 c (by omega) (by omega), e7 c (by omega) (by omega),
        e6 c (by omega) (by omega)])
  have v19 : Val m9 (F endFn L9 0 12) 1 (m.next + 1) .ptr (.ptr pb off 0) :=
    Flow.vmvO v1 (by rw [k9 1 (by decide), k8 1 (by decide), k7 1 (by decide), k6 1 (by decide), k4 1 (by decide),
      k2 1 (by decide), k1 1 (by decide)]) K9 (by omega) id
  have ow79 : m9.Own m7.next := Mem.Own.of_block_eq (e9 _ (by omega) (by omega)) own78
  have sz79 : (m9.blocks m7.next).size = 16 := by rw [e9 _ (by omega) (by omega)]; exact size78
  have op9 := ownI I9 pb plt hmap.own
  -- `entriesView()` into the span.
  obtain ⟨m10, k10, R10, ⟨re10, rn10⟩, W10, I10⟩ := call_w (P := P) (o := o) (k := k5) (fn := endFn) (b := 0) (i := 12)
    (Q := fun m' => m'.read (.ptr m7.next 0 0) .ptr = some ep ∧
      m'.read ((Value.ptr m7.next 0 0).shift 8) u64 = some (.int st.map.mask)) I9 rfl
    (Flow.operands_cons v8.operand (Flow.operands_cons v19.operand Flow.operands_nil)) found_ev
    (spec_ev (.ptr m7.next 0 0) pb off ep st.map.mask)
    ⟨I9.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ow79.root 0, fun _ _ _ e => by cases e; rw [sz79]; decide,
      op9.1, by rw [op9.2]; exact hmap.fits, by rw [rdI I9 _ _ _ plt (Ne.symm npb)]; exact Tb.entp,
      by rw [rdI I9 _ _ _ plt (Ne.symm npb)]; exact hmap.mask, by show st.map.mask < 2 ^ 64; omega,
      by
        rcases T.ents with ⟨h1, h2⟩ | ⟨eb, eo, h1, ow, -⟩
        · exact Or.inl ⟨h1, h2⟩
        · exact Or.inr ⟨eb, eo, h1, (ownI I9 eb (own_lt ow fresh) ow).1.1⟩,
      fun _ _ _ e => by cases e; omega⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => obtain ⟨a, b, W⟩ := hp; exact ⟨rfl, W, a, b⟩
        | some _ => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (fun m' W => keeps_local W I9.next (by omega))
  have hn9 := I9.next
  have hn10 := W10.next
  have mvW10 : ∀ {y c ty v}, Val m9 (F endFn L9 0 12) y c ty v → c < m9.next → c ≠ m7.next →
      Val m10 (F endFn L9 0 13) y c ty v := fun h lt ne =>
    (h.of_keeps W10.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v69 : Val m9 (F endFn L9 0 12) 6 m6.next .ptr (.ptr m5.next 0 0) :=
    vmv (vmv v6 (L' := L8) (b' := 0) (i' := 9) (k8 6 (by decide)) (e8 _ (by omega) (by omega)))
      (k9 6 (by decide)) (e9 _ (by omega) (by omega))
  have ow510 : m10.Own m5.next := W10.keeps.own _ (by omega)
    (Mem.Own.of_block_eq (by rw [e9 _ (by omega) (by omega), e8 _ (by omega) (by omega), e7 _ (by omega) (by omega)])
      own56)
  have sz510 : (m10.blocks m5.next).size = 8 := by
    rw [(W10.keeps.root _ _ (by omega) (Mem.Own.of_block_eq (by rw [e9 _ (by omega) (by omega),
      e8 _ (by omega) (by omega), e7 _ (by omega) (by omega)]) own56).root).2.1, e9 _ (by omega) (by omega),
      e8 _ (by omega) (by omega), e7 _ (by omega) (by omega)]; exact size56
  have ends10 : EndsAt m10 ep st.map.mask := by
    rcases T.ents with ⟨h1, h2⟩ | ⟨eb, eo, h1, ow, sz⟩
    · exact Or.inl ⟨h1, h2⟩
    · have elt := own_lt ow fresh
      have o10 := ownI I10 eb elt ow
      exact Or.inr ⟨eb, eo, h1, o10.1, by rw [o10.2]; exact sz⟩
  -- `span.end()` into the `__wrap_iter`.
  obtain ⟨m11, k11, R11, rd11, W11, I11⟩ := call_w (P := P) (o := o) (k := k10) (fn := endFn) (b := 0) (i := 13)
    (Q := fun m' => m'.read (.ptr m5.next 0 0) .ptr = some (ep.shift (8 * st.map.mask))) I10 rfl
    (Flow.operands_cons (mvW10 v69 (by omega) (by omega)).operand
      (Flow.operands_cons (mvW10 v8 (by omega) (by omega)).operand Flow.operands_nil)) found_se
    (spec_se m5.next 0 m7.next 0 ep st.map.mask)
    ⟨I10.fresh, rfl, ow510, by rw [sz510]; decide, W10.keeps.own _ (by omega) ow79, re10, rn10, ends10⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => obtain ⟨a, W⟩ := hp; exact ⟨rfl, W, a⟩
        | some _ => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (fun m' W => keeps_local W I10.next (by omega))
  have hn11 := W11.next
  have hn10' := I10.next
  have mvW11 : ∀ {y c ty v}, Val m10 (F endFn L9 0 13) y c ty v → c < m10.next → c ≠ m5.next →
      Val m11 (F endFn L9 0 14) y c ty v := fun h lt ne =>
    (h.of_keeps W11.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  -- `live 9`; `to_address(it)` into it.
  obtain ⟨m12, st12, s9, I12, n12, e12, -⟩ := live_val (P := P) (o := o) (k := k11) (fn := endFn) (b := 0) (i := 14)
    (x := 9) (ty := .ptr) I11 rfl
    (by rw [k9 9 (by decide), k8 9 (by decide), k7 9 (by decide), k6 9 (by decide), k4 9 (by decide),
          k2 9 (by decide), k1 9 (by decide)]
        exact loc 9 (by decide)) rfl
  generalize hL12 : L9.set 9 m11.next = L12 at st12 s9 I12
  have k12 : ∀ y, y ≠ 9 → L12[y]? = L9[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
  have v612 : Val m12 (F endFn L12 0 15) 6 m6.next .ptr (.ptr m5.next 0 0) :=
    vmv (mvW11 (mvW10 v69 (by omega) (by omega)) (by omega) (by omega)) (k12 6 (by decide))
      (e12 _ (by omega) (by omega))
  have ow512 : m12.Own m5.next := Mem.Own.of_block_eq (e12 _ (by omega) (by omega)) (W11.keeps.own _ (by omega) ow510)
  obtain ⟨m13, k13, R13, v9, I13, KO13, nx13⟩ := call_val (P := P) (o := o) (k := k11) I12 s9 (by omega) (by omega) rfl
    (Flow.operands_cons v612.operand Flow.operands_nil) found_ta (spec_ta m5.next 0 (ep.shift (8 * st.map.mask)))
    ⟨I12.fresh, rfl, ow512, by rw [read_of_block_eq (e12 _ (by omega) (by omega))]; exact rd11, ends10.admits _⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some w => obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (ends10.admits _)
  have hn12 := I12.next
  have K13 : KeepsOut (m.next + 2) mE m13 [] (fun _ => False) :=
    K9.trans ((keeps_local W10 (by omega) (by omega)).trans ((keeps_local W11 (by omega) (by omega)).trans
      ((KeepsOut.of_eq fun c lt => e12 c (by omega) (by omega)).trans
        (KeepsOut.of_all (Flow.kclean KO13 (fun b lt e => by omega) (by omega))))))
  have v013 : Val m13 (F endFn L12 0 16) 0 (m.next + 0) .ptr (.ptr rb ro 0) :=
    Flow.vmvO v0 (by rw [k12 0 (by decide), k9 0 (by decide), k8 0 (by decide), k7 0 (by decide), k6 0 (by decide),
      k4 0 (by decide), k2 0 (by decide), k1 0 (by decide)]) K13 (by omega) id
  have v413 : Val m13 (F endFn L12 0 16) 4 m3.next .ptr (.ptr cb st.map.mask 0) := by
    have a := vmv v4 (L' := L9) (b' := 0) (i' := 12) (by rw [k9 4 (by decide), k8 4 (by decide), k7 4 (by decide),
      k6 4 (by decide)]) (by rw [e9 _ (by omega) (by omega), e8 _ (by omega) (by omega), e7 _ (by omega) (by omega),
        e6 _ (by omega) (by omega)])
    exact Flow.vmvO (vmv (b' := 0) (i' := 15) (mvW11 (mvW10 a (by omega) (by omega)) (by omega) (by omega))
      (k12 4 (by decide)) (e12 _ (by omega) (by omega))) rfl KO13 (by omega) (by omega)
  have or13 := ownI I13 rb rlt own_r
  -- `Iterator(control, entry)` into the result.
  obtain ⟨m14, k14, R14, it14, W14, I14⟩ := call_w (P := P) (o := o) (k := k13) (fn := endFn) (b := 0) (i := 16)
    (Q := fun m' => IterAt m' rb ro cb ep (st.map.skip st.map.mask)) I13 rfl
    (Flow.operands_cons v013.operand (Flow.operands_cons v413.operand (Flow.operands_cons v9.operand
      Flow.operands_nil))) found_ct (spec_ct rb ro cb ep st.map st.map.mask)
    ⟨I13.fresh, rfl, or13.1, by rw [or13.2]; exact fit, ncb, T.keepsOut fresh ncb I13.keeps, Nat.le_refl _⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => obtain ⟨a, W⟩ := hp; exact ⟨rfl, W, a⟩
        | some _ => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (fun m' W => KeepsOut.of_keeps (W.keeps.mono I13.next) ⟨16, by simp, Nat.le_refl _⟩)
  have st15 := step_ret_none' (P := P) (o := o) (k := k14) (more := []) (m := m14) (fr := F endFn L12 0 17) rfl
  obtain ⟨kO, freshO, deadO, nextO⟩ := I14.release (fr := F endFn L12 0 17) rfl
  have R : Reach P o (endFn.call m [.ptr rb ro 0, .ptr pb off 0] k)
      { mem := m14.release (F endFn L12 0 17), made := k14, stack := [], status := .ret none } := by
    rw [enter_call k acc]
    exact (Reach.one st1).trans R2 |>.trans R3 |>.step st4 |>.trans R5 |>.step st6 |>.trans R7 |>.step st8
      |>.trans R9 |>.trans R10 |>.trans R11 |>.step st12 |>.trans R13 |>.trans R14 |>.step st15
  have gl : (m14.release (F endFn L12 0 17)).globals = m.globals := by
    obtain ⟨n, hn⟩ := R
    have := TbcHeap.Lowered.MapInt.bits_run_globals (P := P) (o := o) n (endFn.call m [.ptr rb ro 0, .ptr pb off 0] k)
    rw [hn] at this; exact this.trans (TbcHeap.LoadFrame.call_globals _ _)
  have rdO : ∀ b o' ty, b < m.next → b ≠ rb →
      (m14.release (F endFn L12 0 17)).read (.ptr b o' 0) ty = m.read (.ptr b o' 0) ty := fun b o' ty lt ne =>
    kO.read b o' 0 ty lt id (by
      intro r hr; simp only [List.mem_singleton] at hr; subst hr
      intro _ _ _ e; cases e; exact Or.inl ne)
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨?_, ⟨cb, ep, ?_, ?_, ?_⟩, ?_⟩
  · exact mapAt_keep hmap fresh npb ng nh rdO
      (fun b lt ow => ⟨kO.owned b lt id ow, (kO.root b _ lt id ow.root).2.1⟩) (fun b lt => kO.kind b lt) gl
  · rw [rdO _ _ _ plt (Ne.symm npb)]; exact Tb.ctrlp
  · rw [rdO _ _ _ plt (Ne.symm npb)]; exact Tb.entp
  · rw [← TbcDs.MapM.skip_mask st.map]
    exact it14.lo (fun c lt => release_low (m := m14) (fr := F endFn L12 0 17) I14.above lt) rlt
  · exact ⟨kO.single, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kO.owned rb rlt id own_r).root ro, freshO, nextO,
      deadO⟩

/-! ## `operator==` -/

/-- What `operator==` needs: two iterators, each in a block reached only through its root, at positions
`p` and `p'` of the `Map` at `off` in block `pb`. -/
def EqPre (ib io jb jo pb off g : Nat) (st : MapState) (p p' : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr ib io 0, .ptr jb jo 0] ∧ m.Own ib ∧ m.Own jb ∧ MapAt m pb off g st ∧
    MapIterAt m ib io pb off p ∧ MapIterAt m jb jo pb off p' ∧ st.map.Pos p ∧ st.map.Pos p'

/-- **`operator==`**: `1` when the two iterators are at one position, else `0`; nothing below the call
changes. -/
theorem eq_correct (P : Program) (ib io jb jo pb off g : Nat) (st : MapState) (p p' : Nat) :
    Triple P operator__Fn_2 (EqPre ib io jb jo pb off g st p p') (RetPost (.int (if p = p' then 1 else 0))) := by
  intro o m vs k ⟨fresh, hvs, own_i, own_j, hmap, ⟨cb, ep, hc, he, ri, _⟩, ⟨cb', _, hc', _, rj, _⟩, pos, pos'⟩
  subst hvs
  rw [hc] at hc'; cases hc'
  have T := mapTable hmap hc he
  have pm : p ≤ st.map.mask := by rcases pos with e | ⟨lt, -⟩ <;> omega
  have pm' : p' ≤ st.map.mask := by rcases pos' with e | ⟨lt, -⟩ <;> omega
  have acc : operator__Fn_2.accepts [.ptr ib io 0, .ptr jb jo 0] = true := by
    simp [Func.accepts, operator__Fn_2, MemTy.admits]
  have F0 : Fr m (m.allocLocals operator__Fn_2.locals [.ptr ib io 0, .ptr jb jo 0]).1 (entry operator__Fn_2 m).locals :=
    Fr.enter fresh
  have v0 : Val (m.allocLocals operator__Fn_2.locals [.ptr ib io 0, .ptr jb jo 0]).1 (entry operator__Fn_2 m) 0
      (m.next + 0) .ptr (.ptr ib io 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals operator__Fn_2.locals [.ptr ib io 0, .ptr jb jo 0]).1 (entry operator__Fn_2 m) 1
      (m.next + 1) .ptr (.ptr jb jo 0) := enter_param rfl rfl
  have l2 : (entry operator__Fn_2 m).locals[2]? = some (m.next + 2) := by simp [operator__Fn_2]
  have nx := F0.inv.next
  have hb2 := F0.inv.below _ (List.mem_of_getElem? l2)
  -- `live 2`; the comparison of the two `control_` into it.
  obtain ⟨m1, st1, F1, s2, -, T1, -⟩ := live_step (P := P) (o := o) (k := k) (fr := entry operator__Fn_2 m) (x := 2)
    (ty := .int ⟨1, false⟩) F0 (by simp [operator__Fn_2]) l2 rfl
  let fr1 : Frame := { entry operator__Fn_2 m with locals := ((entry operator__Fn_2 m).locals.set 2
    (m.allocLocals operator__Fn_2.locals [.ptr ib io 0, .ptr jb jo 0]).1.next) }.next
  have v0' := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have v1' := T1 1 _ _ _ (by decide) (by omega) (by omega) v1
  have ilt := own_lt own_i fresh
  have jlt := own_lt own_j fresh
  have clt := own_lt T.own fresh
  obtain ⟨m2, st2, F2, v2, -, -, -⟩ := assign_step (P := P) (o := o) (k := k) (fr := fr1)
    (rv := .ptrcmp .eq (.copy (.«at» 0 0 .ptr)) (.copy (.«at» 1 0 .ptr)))
    (v := .int (if p = p' then 1 else 0)) F1 s2 (by omega) (by simp [fr1, operator__Fn_2])
    (rvalue_ptrcmp' (op_at (k := 0) v0' (Mem.Own.of_block_eq (F1.low ib ilt) own_i)
        (by rw [Nat.add_zero, F1.rd ilt]; exact ri))
      (op_at (k := 0) v1' (Mem.Own.of_block_eq (F1.low jb jlt) own_j) (by rw [Nat.add_zero, F1.rd jlt]; exact rj))
      (by
        rw [ptrCmp_obj (by rw [F1.low cb clt]; exact T.own.1) (by rw [F1.low cb clt]; exact T.own.1)
          (by rw [F1.low cb clt]; have := T.size; omega) (by rw [F1.low cb clt]; have := T.size; omega)]
        simp))
    (by split <;> rfl)
  obtain ⟨st3, U⟩ := ret_step (P := P) (o := o) (k := k) (fr := fr1.next) F2 v2 (by simp [fr1, operator__Fn_2])
  have R : Reach P o (operator__Fn_2.call m [.ptr ib io 0, .ptr jb jo 0] k) _ :=
    Reach.one (by rw [enter_call k acc]; exact st1) |>.trans (Reach.one st2) |>.trans (Reach.one st3)
  exact R.done (r := .ret (some (.int (if p = p' then 1 else 0)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-! ## Over the lowered program -/

theorem iterEnd_finds :
    program.find __to_addressFn_2.name = some __to_addressFn_2 ∧ program.find operator_Fn_4.name = some operator_Fn_4 ∧
      program.find __to_addressFn.name = some __to_addressFn ∧ program.find dataFn_3.name = some dataFn_3 ∧
      program.find sizeFn_5.name = some sizeFn_5 ∧ program.find __wrap_iterFn.name = some __wrap_iterFn ∧
      program.find controlViewFn.name = some controlViewFn ∧ program.find operator__Fn_3.name = some operator__Fn_3 ∧
      program.find entriesViewFn.name = some entriesViewFn ∧ program.find endFn_2.name = some endFn_2 ∧
      program.find to_addressFn.name = some to_addressFn ∧ program.find skipFn.name = some skipFn ∧
      program.find IteratorFn.name = some IteratorFn := by
  decide +kernel

theorem wrapArrow_program (b o : Nat) (e : Value) : Triple program operator_Fn_4 (FieldPre b o e) (RetPost e) :=
  wrapArrow_correct program iterEnd_finds.1 (toAddrEntry_correct program) b o e

theorem toAddrWrap_program (b o : Nat) (e : Value) : Triple program __to_addressFn (FieldPre b o e) (RetPost e) :=
  toAddrWrap_correct program iterEnd_finds.2.1 wrapArrow_program iterEnd_finds.1 (toAddrEntry_correct program) b o e

theorem toAddr_program (b o : Nat) (e : Value) : Triple program to_addressFn (FieldPre b o e) (RetPost e) :=
  toAddr_correct program iterEnd_finds.2.2.1 toAddrWrap_program b o e

theorem spanEnd_program (rb ro sb so : Nat) (e : Value) (n : Nat) :
    Triple program endFn_2 (SpanEndPre rb ro sb so e n) (SpanEndPost rb ro e n) :=
  spanEnd_correct program iterEnd_finds.2.2.2.1 (spanDataEntry_correct program) iterEnd_finds.2.2.2.2.1
    spanSizeConstEntry_correct iterEnd_finds.2.2.2.2.2.1 (wrapCtor_correct program) rb ro sb so e n

theorem inc_program (ib io pb off g : Nat) (st : MapState) (p : Nat) :
    Triple program operator__Fn (IncPre ib io pb off g st p) (IncPost ib io pb off st p) :=
  inc_correct program iterEnd_finds.2.2.2.2.2.2.2.2.2.2.2.1 skip_program ib io pb off g st p

theorem end_program (rb ro pb off g : Nat) (st : MapState) :
    Triple program endFn (BeginPre rb ro pb off g st) (EndPost rb ro pb off g st) :=
  end_correct program iterEnd_finds.2.2.2.2.2.2.1 controlView_correct iterEnd_finds.2.2.2.2.2.2.2.1
    indexConstByte_correct iterEnd_finds.2.2.2.2.2.2.2.2.1 entriesView_correct iterEnd_finds.2.2.2.2.2.2.2.2.2.1
    spanEnd_program iterEnd_finds.2.2.2.2.2.2.2.2.2.2.1 toAddr_program iterEnd_finds.2.2.2.2.2.2.2.2.2.2.2.2
    ctor_program rb ro pb off g st

theorem eq_program (ib io jb jo pb off g : Nat) (st : MapState) (p p' : Nat) :
    Triple program operator__Fn_2 (EqPre ib io jb jo pb off g st p p') (RetPost (.int (if p = p' then 1 else 0))) :=
  eq_correct program ib io jb jo pb off g st p p'

end TbcHeap.Lowered.MapIterEnd
