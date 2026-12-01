import TbcHeap.VecPush
import TbcHeap.StringView
import TbcHeap.Flow

/-!
# `Vec<int>::copy`, `extend` and the constructor from a span, against `TbcDs.Vec`

`copy(values, count, target)` is a `memcpy` of `4 * count` bytes, which may lie in one block when the
ranges do not overlap: `v.extend(v.view())` with room copies the `Vec`'s values past its size in its own
storage. `extend(values)` receives the `std::span<const int>` as its two scalars (data, size), stores them
into a span object of its own and reads them back through libc++'s `empty()`, `size()` and `data()`. With
room it copies in place; without, it allocates grown storage, copies the values there, relocates its own
values before them and frees its old storage. The copy precedes the free, so the values may lie in the old
storage: the precondition excludes only what `memcpy` cannot do, a source that overlaps the target, which
happens only when the values lie in the `Vec`'s own storage past its size and there is room. The
constructor `Vec(memory, values)` is `reserve(values.size())` then `extend(values)`.

On `malloc`'s null `extend` unwinds `std::bad_alloc` with the `Vec` as it was and nothing allocated, which
`TbcDs`, whose operations cannot fail, does not state.
-/

namespace TbcHeap.Lowered.VecExtend

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.VecInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits ptr_width Mem.Root.canWrite)
open TbcHeap.Lowered.OptionInt (i32_width bool_width)
open TbcHeap.Lowered.StringInt (ViewPre ViewSizePost ViewDataPost ViewEmptyPost field_core empty_core)
open TbcHeap.Flow

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `memcpy` within one block -/

/-- `memcpy` of two ranges that do not overlap runs as `memmove`. -/
theorem memcpy_eq_memmove {o : Oracle} {k : Nat} {m : Mem} {bd od bs os n : Nat} {td ts : Tag}
    (ald : (m.blocks bd).alive = true) (als : (m.blocks bs).alive = true)
    (fd : od + n ≤ (m.blocks bd).size) (fs : os + n ≤ (m.blocks bs).size)
    (disj : bd = bs → od + n ≤ os ∨ os + n ≤ od) :
    Extern.run o k m .memcpy [.ptr bd od td, .ptr bs os ts, .int n] =
      Extern.run o k m .memmove [.ptr bd od td, .ptr bs os ts, .int n] := by
  have r1 : m.range (.ptr bd od td) n = .ok (bd, od, td) := by simp [Mem.range, ald, fd]
  have r2 : m.range (.ptr bs os ts) n = .ok (bs, os, ts) := by simp [Mem.range, als, fs]
  have nu : ¬(bd = bs ∧ ¬(od + n ≤ os ∨ os + n ≤ od)) := fun ⟨e, h⟩ => h (disj e)
  simp only [Extern.run, show (0 : Int) ≤ (n : Int) from Int.natCast_nonneg n, ite_true, Int.toNat_natCast, r1, r2,
    Res.ok_bind, nu, ite_false]

/-- `memcpy_ok` for ranges in one block too, when they do not overlap and one tag reaches both. -/
theorem memcpy_ok' {o : Oracle} {k : Nat} {m : Mem} {bd od bs os n : Nat} {td ts : Tag}
    (wd : m.CanWrite (.ptr bd od td)) (rs : m.CanRead (.ptr bs os ts))
    (same : bd = bs → td = ts ∧ (od + n ≤ os ∨ os + n ≤ od))
    (fd : od + n ≤ (m.blocks bd).size) (fs : os + n ≤ (m.blocks bs).size) :
    ∃ m', Extern.run o k m .memcpy [.ptr bd od td, .ptr bs os ts, .int n] = .ok (m', k, some (.ptr bd od td)) ∧
      (∀ off ty t, off + ty.width ≤ n →
        m'.read (.ptr bd (od + off) t) ty = m.read (.ptr bs (os + off) t) ty) ∧
      (∀ off ty t, off + ty.width ≤ od ∨ od + n ≤ off → m'.read (.ptr bd off t) ty = m.read (.ptr bd off t) ty) ∧
      (∀ b off t ty, b ≠ bd → m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty) ∧
      (∀ b, b ≠ bd → b ≠ bs → m'.blocks b = m.blocks b) ∧
      (∀ b, (m'.blocks b).alive = (m.blocks b).alive ∧ (m'.blocks b).size = (m.blocks b).size ∧
        (m'.blocks b).kind = (m.blocks b).kind) ∧
      m'.CanWrite (.ptr bd od td) ∧ (∀ b off t, b ≠ bd → m.CanRead (.ptr b off t) → m'.CanRead (.ptr b off t)) ∧
      (∀ b n', m.Root b n' → m'.Root b n') ∧ (∀ b, m.Own b → m'.Own b) ∧ m'.next = m.next := by
  have als : (m.blocks bs).alive = true := by obtain ⟨_, _, _, e, al, -⟩ := rs; cases e; exact al
  rw [memcpy_eq_memmove wd.alive als fd fs fun e => (same e).2]
  exact memmove_ok wd rs (fun e => (same e).1) fd fs

/-! ## `copy` -/

/-- What `copy(values, count, target)` needs: a fresh memory; when there is a value to copy, the source's
`4 * count` bytes in a block a tag may read, the target's in a block a tag may write, apart from them: in
another block, or in the same one through the same tag without overlapping. -/
def CopyPre (s t : Value) (c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [s, .int c, t] ∧ MemTy.ptr.admits s = true ∧ MemTy.ptr.admits t = true ∧ 4 * c < 2 ^ 64 ∧
    (0 < c → ∃ sb soff st tb toff tt, s = .ptr sb soff st ∧ t = .ptr tb toff tt ∧ m.CanRead s ∧
      m.CanWrite t ∧ soff + 4 * c ≤ (m.blocks sb).size ∧ toff + 4 * c ≤ (m.blocks tb).size ∧
      (sb = tb → st = tt ∧ (toff + 4 * c ≤ soff ∨ soff + 4 * c ≤ toff)))

theorem copy_correct (P : Program) (nm : P.find "memcpy" = none) (s t : Value) (c : Nat) :
    Triple P copyFn (CopyPre s t c) (RelocPost s t c) := by
  intro orc m vs k ⟨fresh, hvs, as, at', cl, hc⟩
  subst hvs
  have acc : copyFn.accepts [s, .int c, t] = true := by
    simp only [Func.accepts, copyFn]
    simp [as, at']
    simp [MemTy.admits, TbcCore.IntTy.holds]
    omega
  let mE := (m.allocLocals copyFn.locals [s, .int c, t]).1
  let fr := entry copyFn m
  have nextE : mE.next = m.next + 6 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr s := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int c) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) .ptr t := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have lowE : ∀ b, b < m.next → mE.blocks b = m.blocks b := fun b lt => enter_low lt
  -- `live 3`, `0` into it.
  have h3 : fr.locals[3]? = some (m.next + 3) := by simp [fr, copyFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, copyFn]) h3 (by simp [fr, copyFn])
  let m1 := (mE.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 3 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h3 _
  obtain ⟨m2, hw2, v32, o2, n2, f2, a2⟩ := (live_slot h3 (by simp [fr, copyFn]) : Slot m1 fr1 3 mE.next u64).store
    (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, copyFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals := I1.local_ (fun b lt => o2 b (by nx)) (f2 I1.fresh) a2 (by nx)
  have low2 : ∀ b, b < m.next → m2.blocks b = m.blocks b := fun b lt => by
    rw [o2 b (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), lowE b lt]
  -- `live 4`, `count == 0` into it.
  let fr2 := fr1.next
  have h4 : fr2.locals[4]? = some (m.next + 4) := by simp [fr2, fr1, fr, copyFn]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := bool)
    (by simp [fr2, fr1, fr, copyFn]) h4 (by simp [fr2, fr1, fr, copyFn])
  let m3 := (m2.endBlock (m.next + 4)).alloc (Blk.fresh .«local» bool.width)
  have e_m3 : m3.next = m2.next + 1 := by simp [m3]
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 4 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h4 _
  have v13 : Val m3 fr3 1 (m.next + 1) u64 (.int c) :=
    ((v1.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)
  have v33 : Val m3 fr3 3 mE.next u64 (.int 0) := v32.next.live (by decide) (by nx) (by nx)
  let d : Int := if c = 0 then 1 else 0
  obtain ⟨m4, hw4, v44, o4, n4, f4, a4⟩ := (live_slot h4 (by simp [fr2, fr1, fr, copyFn]) :
    Slot m3 fr3 4 m2.next bool).store (v := .int d) (by simp only [d]; split <;> rfl)
  have step4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, copyFn]) (by simp)
      (exec_assign (rvalue_binop' v13.int v33.int (eq_eval (b := 0) (by omega) (by omega))) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals := I3.local_ (fun b lt => o4 b (by nx)) (f4 I3.fresh) a4 (by nx)
  have low4 : ∀ b, b < m.next → m4.blocks b = m.blocks b := fun b lt => by
    rw [o4 b (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), low2 b lt]
  let fr5 := fr3.next.jump (if d = 0 then 2 else 1)
  have step5 : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
      { mem := m4, made := k, stack := [fr5], status := .running } :=
    step_branch' (by simp [fr3, fr2, fr1, fr, copyFn]) v44.next.int
  have hrun : ∀ j, P.run orc (5 + j) (copyFn.call m [s, .int c, t] k) =
      P.run orc j { mem := m4, made := k, stack := [fr5], status := .running } := by
    intro j
    rw [enter_call k acc, show 5 + j = 1 + (1 + (1 + (1 + (1 + j)))) by omega, run_add, run_one, step1, run_add, run_one,
      step2, run_add, run_one, step3, run_add, run_one, step4, run_add, run_one, step5]
  by_cases z : c = 0
  · -- Nothing to copy.
    have d1 : d = 1 := by simp [d, z]
    have hR : P.run orc 6 (copyFn.call m [s, .int c, t] k) =
        { mem := m4.release fr5, made := k, stack := [], status := .ret none } := by
      rw [show 6 = 5 + 1 from rfl, hrun, run_one]
      exact step_ret_none' (by simp [fr5, d1, fr3, fr2, fr1, fr, copyFn])
    refine ⟨6, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨-, freshF, deadF, nextF⟩ := I4.release (fr := fr5) rfl
    refine ⟨fun _ _ _ _ _ _ _ _ j ty le => by have := ty.width_pos; omega, Keeps.of_blocks fun b lt => ?_,
      fun h => absurd h (by omega), freshF, deadF, nextF⟩
    rw [release_low (fr := fr5) I4.above lt, low4 b lt]
  · obtain ⟨sb, soff, st, tb, toff, tt, rfl, rfl, cs, wt, fs, ft, same⟩ := hc (by omega)
    have d0 : d = 0 := by simp [d, z]
    have tlt : tb < m.next := fresh.lt_of_canRead wt.canRead
    have slt : sb < m.next := fresh.lt_of_canRead cs
    -- `live 5`, `count * sizeof(int)` into it.
    have h5 : fr5.locals[5]? = some (m.next + 5) := by simp [fr5, fr3, fr2, fr1, fr, copyFn]
    have step6 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr5) (m := m4) (ty := u64)
      (by simp [fr5, d0, fr3, fr2, fr1, fr, copyFn]) h5 (by simp [fr5, fr3, fr2, fr1, fr, copyFn])
    let m5 := (m4.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
    have e_m5 : m5.next = m4.next + 1 := by simp [m5]
    let fr6 : Frame := { fr5 with locals := fr5.locals.set 5 m4.next }.next
    have I5 : Inv [] (fun _ => False) m m5 fr6.locals := I4.live h5 _
    have v15 : Val m5 fr6 1 (m.next + 1) u64 (.int c) :=
      ((v13.of_block_eq (o4 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx)
    obtain ⟨m6, hw6, v56, o6, n6, f6, a6⟩ := (live_slot h5 (by simp [fr5, fr3, fr2, fr1, fr, copyFn]) :
      Slot m5 fr6 5 m4.next u64).store (v := .int ((c * 4 : Nat) : Int)) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step7 : P.step orc { mem := m5, made := k, stack := [fr6], status := .running } =
        { mem := m6, made := k, stack := [fr6.next], status := .running } :=
      step_stmt (by simp [fr6, fr5, d0, fr3, fr2, fr1, fr, copyFn]) (by simp)
        (exec_assign (rvalue_binop' v15.int (int_const 4) (mul_eval (a := c) (b := 4) (by omega) (by omega) (by omega))) hw6)
    have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I5.local_ (fun b lt => o6 b (by nx)) (f6 I5.fresh) a6 (by nx)
    have low6 : ∀ b, b < m.next → m6.blocks b = m.blocks b := fun b lt => by
      rw [o6 b (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), low4 b lt]
    -- `memcpy(target, values, count * sizeof(int))`.
    let fr7 := fr6.next
    have v07 : Val m6 fr7 0 (m.next + 0) .ptr (.ptr sb soff st) :=
      ((((((v0.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq
        (o4 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx)).of_block_eq (o6 _ (by nx)) |>.next
    have v27 : Val m6 fr7 2 (m.next + 2) .ptr (.ptr tb toff tt) :=
      ((((((v2.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq
        (o4 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx)).of_block_eq (o6 _ (by nx)) |>.next
    have ev : m6.operands fr7 [.copy (.var 2), .copy (.var 0), .copy (.var 5)] =
        .ok (m6, [.ptr tb toff tt, .ptr sb soff st, .int ((c * 4 : Nat) : Int)]) := by
      have v5' : Val m6 fr7 5 m4.next u64 (.int ((c * 4 : Nat) : Int)) := v56.next
      simp only [Mem.operands, v27.operand, v07.operand, v5'.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨m7, hr7, cp, outd, oth, eqo, same7, wr7, can7, root7, own7, nx7⟩ := memcpy_ok' (o := orc) (k := k) (m := m6)
      (n := c * 4) (canWrite_of_block_eq (low6 tb tlt) wt) (canRead_of_block_eq (low6 sb slt) cs)
      (fun e => by obtain ⟨e1, e2⟩ := same e.symm; exact ⟨e1.symm, by omega⟩)
      (by rw [low6 tb tlt]; omega) (by rw [low6 sb slt]; omega)
    have step8 : P.step orc { mem := m6, made := k, stack := [fr7], status := .running } =
        { mem := m7, made := k, stack := [fr7], status := .ret (some (.ptr tb toff tt)) } :=
      step_extern (dest := none) (by simp [fr7, fr6, fr5, d0, fr3, fr2, fr1, fr, copyFn]) nm rfl ev hr7
    have step9 : P.step orc { mem := m7, made := k, stack := [fr7], status := .ret (some (.ptr tb toff tt)) } =
        { mem := m7, made := k, stack := [fr7.next], status := .running } :=
      step_resume (g := "memcpy") (args := [.copy (.var 2), .copy (.var 0), .copy (.var 5)])
        (by simp [fr7, fr6, fr5, d0, fr3, fr2, fr1, fr, copyFn])
    have step10 : P.step orc { mem := m7, made := k, stack := [fr7.next], status := .running } =
        { mem := m7.release fr7.next, made := k, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr7, fr6, fr5, d0, fr3, fr2, fr1, fr, copyFn])
    have hR : P.run orc (5 + (1 + (1 + (1 + (1 + 1))))) (copyFn.call m [.ptr sb soff st, .int c, .ptr tb toff tt] k) =
        { mem := m7.release fr7.next, made := k, stack := [], status := .ret none } := by
      rw [hrun, run_add, run_one, step6, run_add, run_one, step7, run_add, run_one, step8, run_two, step9, step10]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    -- What the copy keeps, as `Keeps` of the target's bytes.
    have kmc : Keeps m6.next m6 m7 (.ptr tb toff tt) (4 * c) := by
      refine ⟨fun b o t' ty lt out => ?_, fun b o t' lt ap c' => ?_, fun b k' lt r => root7 b k' r,
        fun b lt ow => own7 b ow, fun b lt d' => by rw [(same7 b).1]; exact d', fun b lt => (same7 b).2.2⟩
      · by_cases e : b = tb
        · subst e
          rcases out _ _ _ rfl with h | h | h
          · exact absurd rfl h
          · exact outd o ty t' (Or.inl h)
          · exact outd o ty t' (Or.inr (by omega))
        · exact oth b o t' ty e
      · exact can7 b o t' (ap _ _ _ rfl) c'
    have fresh7 : m7.Fresh := I6.fresh.extern hr7
    have I7 : Inv [(.ptr tb toff tt, 4 * c)] (fun _ => False) m m7 fr6.locals :=
      (I6.weaken (by simp) (by simp)).call (KeepsOut.of_keeps kmc ⟨4 * c, by simp, Nat.le_refl _⟩)
        (fun b le => fresh7 b (by rw [nx7]; exact le)) fresh7 (Nat.le_of_eq nx7.symm)
    obtain ⟨kF, freshF, deadF, nextF⟩ := I7.release (fr := fr7.next) rfl
    refine ⟨fun sb' soff' st' tb' toff' tt' es et j ty le => ?_, kF.single, fun _ => ?_, freshF, deadF, nextF⟩
    · cases es; cases et
      rw [read_of_block_eq (release_low (fr := fr7.next) I7.above tlt), cp j ty tt (by omega),
        read_of_block_eq (low6 sb slt)]
      exact Mem.read_tag _ _ _ _ _ _
    · exact canWrite_of_block_eq (release_low (fr := fr7.next) I7.above tlt) wr7

/-! ## `std::span<const int>`'s `size()`, `data()` and `empty()` -/

theorem spanSize_correct (P : Program) : ∀ r p n, Triple P sizeFn_3 (ViewPre r p n) (ViewSizePost n) := by
  intro r p n orc m vs k ⟨fresh, hvs, can, _, rd⟩
  subst hvs
  obtain ⟨j, m', hrun, ld, -⟩ := field_core P sizeFn_3 rfl rfl 8 u64 rfl fresh can rd orc k
  exact ⟨j, .ret (some (.int n)), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld⟩⟩

theorem spanData_correct (P : Program) : ∀ r p n, Triple P dataFn_3 (ViewPre r p n) (ViewDataPost p) := by
  intro r p n orc m vs k ⟨fresh, hvs, can, rd, _⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  obtain ⟨j, m', hrun, ld, -⟩ := field_core P dataFn_3 rfl rfl 0 .ptr rfl fresh can (by simpa [Value.shift] using rd) orc k
  exact ⟨j, .ret (some p), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld⟩⟩

/-- `span<const int>::empty()`, lowered as `string_view::empty()` is. -/
theorem spanEmpty_correct (P : Program) : ∀ r p n, Triple P emptyFn_3 (ViewPre r p n) (ViewEmptyPost n) :=
  empty_core P emptyFn_3.name emptyFn_3.display

/-! ## A frame's steps under `Inv`, with blocks it allocated ahead of its locals -/

section Kit

variable {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {H L : List Nat} {b i x b0 : Nat}
  {rs : List (Value × Nat)} {own : Nat → Prop}

theorem set_app (H L : List Nat) (x n : Nat) : (H ++ L).set (H.length + x) n = H ++ L.set x n := by
  rw [List.set_append_right _ _ (by omega)]; simp

/-- `live x` of a scalar local. -/
theorem hlive {ty : MemTy} (I : Inv rs own m0 m (H ++ L)) (hs : (F fn L b i).stmt? = some (.live x))
    (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.val ty)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      Slot m' (F fn (L.set x m.next) b (i + 1)) x m.next ty ∧ Inv rs own m0 m' (H ++ L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) := by
  have h0' : (H ++ L)[H.length + x]? = some b0 := by
    rw [List.getElem?_append_right (by omega), Nat.add_sub_cancel_left]; exact h0
  have I' := I.live h0' (Blk.fresh .«local» ty.width)
  rw [set_app] at I'
  exact ⟨_, step_stmt hs (by simp) (exec_live h0 ht), live_slot (fr := F fn L b i) h0 ht, I', by simp, live_eq m b0 _⟩

/-- `x := rv`, whose operands may load, from `m` to `m1`. -/
theorem hassign {ty : MemTy} {rv : Rvalue} {v : Value} {m1 : Mem} {bx : Nat} (I1 : Inv rs own m0 m1 (H ++ L))
    (S1 : Slot m1 (F fn L b i) x bx ty) (hbx : m0.next ≤ bx) (hs : (F fn L b i).stmt? = some (.assign (.var x) rv))
    (hr : m.rvalue (F fn L b i) rv = .ok (m1, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ Inv rs own m0 m' (H ++ L) ∧
      Val m' (F fn L b (i + 1)) x bx ty v ∧ m'.next = m1.next ∧ ∀ c, c ≠ bx → m'.blocks c = m1.blocks c := by
  obtain ⟨m', hw, v', o', n', f', a'⟩ := S1.store adm
  exact ⟨m', step_stmt hs (by simp) (exec_assign hr hw),
    I1.local_ (fun c lt => o' c (by omega)) (f' I1.fresh) a' (by omega), v'.next, n', o'⟩

/-- `x := g(args)`, a callee that returns `U` and only loads. -/
theorem hcall {ty : MemTy} {g : String} {f : Func} {args : List Operand} {vs : List Value} {U : Value} {bx : Nat}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I : Inv rs own m0 m (H ++ L)) (S : Slot m (F fn L b i) x bx ty) (hbx : m0.next ≤ bx) (bxlt : bx < m.next)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args))
    (ev : m.operands (F fn L b i) args = .ok (m, vs)) (found : P.find g = some f) (spec : Triple P f pre post)
    (hpre : pre m vs) (hpost : ∀ r m', post m vs r m' → r = .ret (some U) ∧ Loads m m') (adm : ty.admits U = true) :
    ∃ m2 m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ Inv rs own m0 m' (H ++ L) ∧
      Val m' (F fn L b (i + 1)) x bx ty U ∧ KeepsAll m.next m m2 ∧ m.next ≤ m2.next ∧ m'.next = m2.next ∧
      ∀ c, c ≠ bx → m'.blocks c = m2.blocks c := by
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hpre
  obtain ⟨rfl, ld⟩ := hpost _ _ hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have K := loads_all ld
  obtain ⟨m3, hw, v3, o3, n3, f3, a3⟩ := (S.of_keepsOut (KeepsOut.of_all (rs := []) (own := fun _ => False) K)
    bxlt id).store adm
  have I2 := I.loadsP ld
  exact ⟨m2, m3, k2, (show Reach P o _ _ from ⟨n2, hs2⟩).step (step_resume_some hs hw),
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (by omega), v3.next, K, ld.next, n3, o3⟩

-- `Flow.assign_at`, which also keeps the block's size
/-- `*(r + off) = rv` into a block reached only through its root. -/
theorem assign_at' {ty : MemTy} {rv : Rvalue} {v : Value} {r br bo ob off : Nat}
    (hs : (F fn L b i).stmt? = some (.assign (.«at» r off ty) rv)) (hr' : Val m (F fn L b i) r br .ptr (.ptr bo ob 0))
    (ow : m.Own bo) (fits : ob + off + ty.width ≤ (m.blocks bo).size)
    (hr : m.rvalue (F fn L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ m.store (.ptr bo (ob + off) 0) ty v = .ok m' ∧
      m'.read (.ptr bo (ob + off) 0) ty = some v ∧ m'.Own bo ∧ (m'.blocks bo).size = (m.blocks bo).size ∧
      (∀ c, c ≠ bo → m'.blocks c = m.blocks c) := by
  obtain ⟨m', hs', ow', rd, sz, -, oth⟩ := store_own (off := ob + off) ow fits adm
  have hoff : m.offset (.ptr bo ob 0) off 1 = .ok (.ptr bo (ob + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  exact ⟨m', step_stmt hs (by simp) (exec_assign hr (write_at hr'.loc hr'.own hr'.read hoff hs')), hs', rd, ow', sz, oth⟩

end Kit

/-! ## `extend` -/

/-- The `int`s at `p` read `values`, through a tag that may read them. -/
def IntsAt (m : Mem) (p : Value) (values : List Int) : Prop :=
  ∃ sb so st, p = .ptr sb so st ∧ m.CanRead p ∧
    ∀ i (h : i < values.length), m.read (.ptr sb (so + 4 * i) st) i32 = some (.int values[i])

/-- What `extend(values)` needs: a fresh memory; `this` designating a `Vec`; the span's data, a pointer,
and its size, the number of `values`, whose bytes, as an object's, are at most `PTRDIFF_MAX`; and, when
there is a value, the `int`s at the data reading `values`, which with room must not overlap the slots past
the size they are copied to, when they lie in the `Vec`'s own storage. -/
def ExtendPre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (p : Value) (values : List Int) (m : Mem)
    (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, p, .int values.length] ∧ VecAt m pb off v l ∧ MemTy.ptr.admits p = true ∧
    4 * values.length ≤ ptrdiffMax ∧
    (values ≠ [] → IntsAt m p values ∧ ∀ sb so st hb, p = .ptr sb so st → Owns m pb off hb → sb = hb →
      v.size + values.length ≤ v.raw.cap → so + 4 * values.length ≤ 4 * v.size ∨ 4 * (v.size + values.length) ≤ so)

/-- On a return, the `Vec` is modeled by what `Vec.extend` gives, holding the list with `values` appended,
its allocator as it was; nothing else below the call changed but its 32 bytes and the storage it owned; with
no value it only loaded; with room its storage is the block it was and nothing from `m.next` on is alive;
without room, its old storage is freed and its new storage, a block from `m.next` on, is the only one alive
from there. Only without room does it unwind, with the `Vec` as it was and nothing allocated:
`std::bad_alloc` on `malloc`'s null when the grown capacity's bytes fit `PTRDIFF_MAX`,
`std::bad_array_new_length` when they pass it. `TbcDs`'s `extend` cannot fail, so that half is new
specification. It never traps. -/
def ExtendPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (values : List Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ v', v.extend 16 values = .ok v' ∧ VecAt m' pb off v' (l ++ values) ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧ (values = [] → Loads m m') ∧
      ((v.size + values.length ≤ v.raw.cap ∧ (∀ hb, Owns m' pb off hb ↔ Owns m pb off hb) ∧ m'.DeadFrom m.next) ∨
        (v.raw.cap < v.size + values.length ∧ (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
          (∀ hb, Owns m' pb off hb → m.next ≤ hb) ∧
          ∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b)) ∧
      m'.Fresh ∧ m.next ≤ m'.next
  | .unwind e, m' => v.raw.cap < v.size + values.length ∧
      ((e = "std::bad_alloc" ∧ TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length) ≤ maxCount) ∨
        (e = "std::bad_array_new_length" ∧ maxCount < TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length))) ∧
      VecAt m' pb off v l ∧ KeepsAll m.next m m' ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- What the model's `extend` gives: the values appended, the capacity as it was when there was room,
grown otherwise. -/
theorem extend_shape {v v' : TbcDs.Vec Int} {l values : List Int} (h : v.Rep l) (he : v.extend 16 values = .ok v') :
    v'.size = v.size + values.length ∧
      v'.raw.cap = if v.size + values.length ≤ v.raw.cap then v.raw.cap
        else TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length) := by
  unfold TbcDs.Vec.extend at he
  by_cases e : values = []
  · subst e
    simp only [ite_true, Res.pure_eq, Res.ok.injEq] at he
    subst he
    simp [h.2.1]
  · rw [ite_eq_right e] at he
    by_cases room : v.size + values.length ≤ v.raw.cap
    · rw [ite_eq_left room] at he
      obtain ⟨r1, he1, hc1, -⟩ := TbcDs.constructList_ok values v.raw v.size room (fun k hk => h.slot_ge (by omega))
      simp only [he1, Res.ok_bind, Res.pure_eq, Res.ok.injEq] at he
      subst he
      exact ⟨rfl, by rw [ite_eq_left room]; exact hc1⟩
    · rw [ite_eq_right room] at he
      have hcap : v.size + values.length ≤ TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length) :=
        TbcDs.Vec.grown_ge _ _ _
      obtain ⟨s1, he1, hcs1, hss1⟩ := TbcDs.constructList_ok values
        (TbcDs.Raw.fresh (TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length))) v.size (by simp [TbcDs.Raw.fresh]; omega)
        (fun k hk => rfl)
      obtain ⟨src', dst', he2, -, hcd, -, -⟩ := TbcDs.relocate_ok v.size v.raw s1 0 0
        (fun k hk => ⟨by have := h.2.1; omega, by simpa using h.slot_lt hk⟩)
        (fun k hk => ⟨by rw [hcs1]; simp [TbcDs.Raw.fresh]; omega, by rw [hss1]; rw [ite_eq_right (by omega)]; rfl⟩)
      simp only [he1, Res.ok_bind, he2, Res.pure_eq, Res.ok.injEq] at he
      subst he
      exact ⟨rfl, by rw [ite_eq_right room, hcd, hcs1]; rfl⟩

/-- A pointer that may read a block reached only through its root is through the root. -/
theorem tag_of_own {m : Mem} {b o : Nat} {t : Tag} (ow : m.Own b) (c : m.CanRead (.ptr b o t)) : t = 0 := by
  obtain ⟨_, _, _, e, -, pt, p0, hpt, -⟩ := c
  cases e
  rw [ow.2] at hpt
  simp only [rootOnly] at hpt
  by_cases e : t = 0
  · exact e
  · simp [e] at hpt

/-- The span object `extend` builds: its data at `+0`, its size at `+8`, in a block reached only through
its root. -/
structure SpanAt (m : Mem) (sp : Nat) (p : Value) (n : Nat) : Prop where
  own : m.Own sp
  data : m.read (.ptr sp 0 0) .ptr = some p
  count : m.read (.ptr sp 8 0) u64 = some (.int n)

theorem SpanAt.of_eq {m m' : Mem} {sp : Nat} {p : Value} {n : Nat} (h : SpanAt m sp p n) (e : m'.blocks sp = m.blocks sp) :
    SpanAt m' sp p n :=
  ⟨Mem.Own.of_block_eq e h.own, by rw [read_of_block_eq e]; exact h.data,
    by rw [read_of_block_eq e]; exact h.count⟩

theorem SpanAt.of_all {N : Nat} {m m' : Mem} {sp : Nat} {p : Value} {n : Nat} (h : SpanAt m sp p n) (K : KeepsAll N m m')
    (lt : sp < N) : SpanAt m' sp p n :=
  ⟨(K .null 0).own sp lt h.own,
    by rw [(K .null 0).read sp 0 0 .ptr lt fun _ _ _ e => by cases e]; exact h.data,
    by rw [(K .null 0).read sp 8 0 u64 lt fun _ _ _ e => by cases e]; exact h.count⟩

theorem SpanAt.pre {m : Mem} {sp : Nat} {p : Value} {n : Nat} (h : SpanAt m sp p n) (fresh : m.Fresh) :
    ViewPre (.ptr sp 0 0) p n m [.ptr sp 0 0] :=
  ⟨fresh, rfl, h.own.root.canRead 0, h.data, h.count⟩

/-- `ViewEmptyPost`, `ViewSizePost` and `ViewDataPost` return what they say and only load. -/
theorem emptyPost_val {n : Nat} {m m' : Mem} {vs : List Value} {r : Outcome} (hp : ViewEmptyPost n m vs r m') :
    r = .ret (some (.int (if n = 0 then 1 else 0))) ∧ Loads m m' := by
  rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
  obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩

theorem sizePost_val {n : Nat} {m m' : Mem} {vs : List Value} {r : Outcome} (hp : ViewSizePost n m vs r m') :
    r = .ret (some (.int n)) ∧ Loads m m' := by
  rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
  obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩

theorem dataPost_val {p : Value} {m m' : Mem} {vs : List Value} {r : Outcome} (hp : ViewDataPost p m vs r m') :
    r = .ret (some p) ∧ Loads m m' := by
  rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
  obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩

theorem growPost_val {c r0 : Nat} {m m' : Mem} {vs : List Value} {r : Outcome} (hp : GrowPost c r0 m vs r m') :
    r = .ret (some (.int (TbcDs.Vec.grown 16 c r0))) ∧ Loads m m' := by
  rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
  obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩

/-- The values' bytes lie in a block of at least their size: their last `int` reads. -/
theorem ints_fit {m : Mem} {sb so : Nat} {st : Tag} {values : List Int} (npos : 0 < values.length)
    (rv : ∀ i (hi : i < values.length), m.read (.ptr sb (so + 4 * i) st) i32 = some (.int values[i])) :
    so + 4 * values.length ≤ (m.blocks sb).size := by
  have := (Mem.read_bounds (rv (values.length - 1) (by omega))).2
  rw [i32_width] at this; omega

/-- The values, read in `m`, still read in `M`, when the frame from `m` kept every object. -/
theorem ints_keep {m M : Mem} {L : List Nat} {sb so : Nat} {st : Tag} {values : List Int} (I : Inv [] (fun _ => False) m M L)
    (slt : sb < m.next) (rv : ∀ i (hi : i < values.length), m.read (.ptr sb (so + 4 * i) st) i32 = some (.int values[i])) :
    ∀ i (hi : i < values.length), M.read (.ptr sb (so + 4 * i) st) i32 = some (.int values[i]) := fun i hi => by
  rw [I.keeps.read sb _ st i32 slt id (by simp)]; exact rv i hi

set_option maxHeartbeats 8000000 in
/-- With room: `copy(values.data(), values.size(), items_ + size_)`, then `size_ = count`. -/
theorem ext_room (P : Program) (nm : P.find "memcpy" = none) (found_c : P.find copyFn.name = some copyFn)
    (found_s : P.find sizeFn_3.name = some sizeFn_3) (found_dt : P.find dataFn_3.name = some dataFn_3)
    {pb off : Nat} {v : TbcDs.Vec Int} {l values : List Int} {sb so : Nat} {st : Tag} {m M : Mem} {L : List Nat}
    {o : Oracle} {k : Nat} {vs : List Value} {sp b4 b6 : Nat}
    (fresh : m.Fresh) (h : VecAt m pb off v l) (small : 4 * values.length ≤ ptrdiffMax) (npos : 0 < values.length)
    (cs : m.CanRead (.ptr sb so st))
    (rv : ∀ i (hi : i < values.length), m.read (.ptr sb (so + 4 * i) st) i32 = some (.int values[i]))
    (nov : ∀ hb, Owns m pb off hb → sb = hb → so + 4 * values.length ≤ 4 * v.size ∨ 4 * (v.size + values.length) ≤ so)
    (room : v.size + values.length ≤ v.raw.cap)
    (I : Inv [] (fun _ => False) m M L)
    (v0 : Val M (F extendFn L 4 0) 0 m.next .ptr (.ptr pb off 0))
    (v4 : Val M (F extendFn L 4 0) 4 b4 .ptr (.ptr sp 0 0))
    (v6 : Val M (F extendFn L 4 0) 6 b6 u64 (.int ((v.size + values.length : Nat) : Int)))
    (SA : SpanAt M sp (.ptr sb so st) values.length)
    (l20 : L[20]? = some (m.next + 20)) (l21 : L[21]? = some (m.next + 21)) (l22 : L[22]? = some (m.next + 22))
    (hb4 : m.next + 23 ≤ b4) (hb6 : m.next + 23 ≤ b6) (hsp : m.next + 23 ≤ sp) (lt4 : b4 < M.next) (lt6 : b6 < M.next)
    (ltsp : sp < M.next) :
    Fin P o (St M k (F extendFn L 4 0)) (fun r m' => ExtendPost pb off v l values m vs r m' ∧
      (TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length) ≤ maxCount → Granted o r)) := by
  have plt := h.lt fresh
  obtain ⟨nr, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨q0, rq0, adq0⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  have slt : sb < m.next := fresh.lt_of_canRead cs
  have nlt : values.length < 2 ^ 61 := by simp only [ptrdiffMax] at small; omega
  obtain ⟨hb, rfl, hne, ha⟩ : ∃ hb, it = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr m hb v.raw := by
    rcases hi with ⟨-, c0⟩ | hi
    · omega
    · exact hi
  have hlt := ha.lt fresh
  have hn := I.next
  have hM := I.below
  have rdI : ∀ (mm : Mem) (LL : List Nat), Inv [] (fun _ => False) m mm LL → ∀ b o t ty, b < m.next →
      mm.read (.ptr b o t) ty = m.read (.ptr b o t) ty := fun mm LL I b o t ty lt => I.keeps.read b o t ty lt id (by simp)
  -- `live 20`, `values.data()` into it.
  obtain ⟨m1, st1, sl20, I1, n1, e1⟩ := hlive (P := P) (o := o) (k := k) (fn := extendFn) (H := []) (b := 4)
    (i := 0) (x := 20) (ty := .ptr) I rfl l20 rfl
  generalize hL1 : L.set 20 M.next = L1 at st1 sl20 I1
  have g1 : ∀ y, y ≠ 20 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v41 : Val m1 (F extendFn L1 4 1) 4 b4 .ptr (.ptr sp 0 0) := vmv v4 (g1 4 (by decide)) (e1 _ (by omega) (by omega))
  obtain ⟨m2', m2, k2, R2, I2, v20, K2, nx2', nx2, o2⟩ := hcall (P := P) (o := o) (k := k) (fn := extendFn) (H := [])
    (b := 4) (i := 1) (x := 20) (ty := .ptr) (f := dataFn_3) (U := .ptr sb so st) (vs := [.ptr sp 0 0]) I1 sl20
    (by omega) (by omega) rfl (by simp only [Mem.operands, v41.operand, Res.ok_bind, Res.pure_eq]) found_dt
    (spanData_correct P (.ptr sp 0 0) (.ptr sb so st) values.length)
    ((SA.of_eq (e1 _ (by omega) (by omega))).pre I1.fresh) (fun r m' hp => dataPost_val hp) rfl
  have mv2 : ∀ {y c ty w}, Val M (F extendFn L 4 0) y c ty w → y ≠ 20 → c < M.next → c ≠ m.next + 20 →
      Val m2 (F extendFn L1 4 2) y c ty w := fun hv ne lt c20 =>
    vmv (vmvK (b' := 4) (i' := 1) (vmv (b' := 4) (i' := 1) hv (g1 _ ne) (e1 _ c20 (by omega))) rfl K2 (by omega)) rfl
      (o2 _ (by omega))
  have SA2 : SpanAt m2 sp (.ptr sb so st) values.length :=
    (((SA.of_eq (e1 _ (by omega) (by omega))).of_all K2 (by omega)).of_eq (o2 _ (by omega)))
  -- `live 21`, `values.size()` into it.
  obtain ⟨m3, st3, sl21, I3, n3, e3⟩ := hlive (P := P) (o := o) (k := k2) (fn := extendFn) (H := []) (b := 4)
    (i := 2) (x := 21) (ty := u64) I2 rfl (by rw [g1 21 (by decide)]; exact l21) rfl
  generalize hL3 : L1.set 21 m2.next = L3 at st3 sl21 I3
  have g3 : ∀ y, y ≠ 21 → L3[y]? = L1[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v43 : Val m3 (F extendFn L3 4 3) 4 b4 .ptr (.ptr sp 0 0) :=
    vmv (mv2 v4 (by decide) (by omega) (by omega)) (g3 4 (by decide)) (e3 _ (by omega) (by omega))
  obtain ⟨m4', m4, k4, R4, I4, v21, K4, nx4', nx4, o4⟩ := hcall (P := P) (o := o) (k := k2) (fn := extendFn) (H := [])
    (b := 4) (i := 3) (x := 21) (ty := u64) (f := sizeFn_3) (U := .int values.length) (vs := [.ptr sp 0 0]) I3 sl21
    (by omega) (by omega) rfl (by simp only [Mem.operands, v43.operand, Res.ok_bind, Res.pure_eq]) found_s
    (spanSize_correct P (.ptr sp 0 0) (.ptr sb so st) values.length)
    ((SA2.of_eq (e3 _ (by omega) (by omega))).pre I3.fresh) (fun r m' hp => sizePost_val hp) (holds64 (by omega))
  have mv4 : ∀ {y c ty w}, Val m2 (F extendFn L1 4 2) y c ty w → y ≠ 21 → c < m2.next → c ≠ m.next + 21 →
      Val m4 (F extendFn L3 4 4) y c ty w := fun hv ne lt c21 =>
    vmv (vmvK (b' := 4) (i' := 3) (vmv (b' := 4) (i' := 3) hv (g3 _ ne) (e3 _ c21 (by omega))) rfl K4 (by omega)) rfl
      (o4 _ (by omega))
  -- `live 22`, `items_ + size_` into it.
  obtain ⟨m5a, st5a, sl22, I5a, n5a, e5a⟩ := hlive (P := P) (o := o) (k := k4) (fn := extendFn) (H := []) (b := 4)
    (i := 4) (x := 22) (ty := .ptr) I4 rfl (by rw [g3 22 (by decide), g1 22 (by decide)]; exact l22) rfl
  generalize hL5 : L3.set 22 m4.next = L5 at st5a sl22 I5a
  have g5 : ∀ y, y ≠ 22 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have v05a : Val m5a (F extendFn L5 4 5) 0 m.next .ptr (.ptr pb off 0) :=
    vmv (mv4 (mv2 v0 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)) (g5 0 (by decide))
      (e5a _ (by omega) (by omega))
  have can5 : m5a.CanRead (.ptr pb off 0) := (I5a.keeps.root pb nr plt id root).canRead off
  obtain ⟨m5b, opI, hlI, -, nxI, -, -⟩ := operand_field (k := 8) v05a.loc v05a.own v05a.read can5
    (by rw [rdI _ _ I5a _ _ _ _ plt]; exact ri)
  obtain ⟨m5c, opS, hlS, -, nxS, -, -⟩ := operand_field (k := 16) (v05a.of_load hlI).loc (v05a.of_load hlI).own
    (v05a.of_load hlI).read (((I5a.load hlI).keeps.root pb nr plt id root).canRead off)
    (by rw [rdI _ _ (I5a.load hlI) _ _ _ _ plt]; exact h.size)
  have ha5c : HeapArr m5c hb v.raw := ha.of_keepsOut ((I5a.load hlI).load hlS).keeps hlt id (by simp)
  have off5 : m5c.offset (.ptr hb 0 0) (v.size : Int) 4 = .ok (.ptr hb (0 + v.size * 4) 0) :=
    offset_scaled _ 4 ha5c.own.1 (by rw [ha5c.size]; omega)
  obtain ⟨m5, st5, I5, v22, n5, o5⟩ := hassign (P := P) (o := o) (k := k4) (fn := extendFn) (H := []) (b := 4) (i := 5)
    (x := 22) (ty := .ptr) (m := m5a) ((I5a.load hlI).load hlS) ((sl22.of_load hlI).of_load hlS) (by omega) rfl
    (rvalue_offset' opI (int_of_operand opS) off5) rfl
  have mv5 : ∀ {y c ty w}, Val m4 (F extendFn L3 4 4) y c ty w → y ≠ 22 → c < m4.next → c ≠ m.next + 22 →
      Val m5 (F extendFn L5 4 6) y c ty w := fun hv ne lt c22 =>
    vmv (((vmv (b' := 4) (i' := 5) hv (g5 _ ne) (e5a _ c22 (by omega))).of_load hlI).of_load hlS) rfl (o5 _ (by omega))
  -- `copy(values.data(), values.size(), items_ + size_)`.
  have v205 := mv5 (vmv (b' := 4) (i' := 4) v20 (g3 20 (by decide)) (e3 _ (by omega) (by omega))
    |> fun w => vmvK (b' := 4) (i' := 4) w rfl K4 (by omega) |> fun w => vmv (b' := 4) (i' := 4) w rfl (o4 _ (by omega)))
    (by decide) (by omega) (by omega)
  have v215 := mv5 v21 (by decide) (by omega) (by omega)
  have ev : m5.operands (F extendFn L5 4 6) [.copy (.var 20), .copy (.var 21), .copy (.var 22)] =
      .ok (m5, [.ptr sb so st, .int values.length, .ptr hb (0 + v.size * 4) 0]) := by
    simp only [Mem.operands, v205.operand, v215.operand, v22.operand, Res.ok_bind, Res.pure_eq]
  have ha5 : HeapArr m5 hb v.raw := ha.of_keepsOut I5.keeps hlt id (by simp)
  have rv5 := ints_keep I5 slt rv
  have preC : CopyPre (.ptr sb so st) (.ptr hb (0 + v.size * 4) 0) values.length m5
      [.ptr sb so st, .int values.length, .ptr hb (0 + v.size * 4) 0] := by
    refine ⟨I5.fresh, rfl, rfl, rfl, by omega, fun _ => ⟨sb, so, st, hb, 0 + v.size * 4, 0, rfl, rfl,
      I5.keeps.can sb so st slt id (by simp) cs, Mem.Root.canWrite ha5.own.root _, ints_fit npos rv5,
      by rw [ha5.size]; omega, fun e => ?_⟩⟩
    subst e
    exact ⟨tag_of_own ha.own cs, by rcases nov sb ri rfl with h' | h' <;> omega⟩
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := o) (s := St m5 k4 (F extendFn L5 4 6)) (dest := none)
    (copy_correct P nm (.ptr sb so st) (.ptr hb (0 + v.size * 4) 0) values.length) rfl rfl rfl ev found_c preC
  cases r6 with
  | trap => exact hp6.elim
  | unwind _ => exact hp6.elim
  | ret rv6 =>
  cases rv6 with
  | some _ => exact hp6.elim
  | none =>
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  obtain ⟨cp6, kp6, wr6, fresh6, dead6, next6⟩ := hp6
  have I6 : Inv [] (· = hb) m m6 L5 :=
    (I5.weaken (by simp) (by simp)).call (KeepsOut.of_keeps_in kp6 fun _ _ _ e => by cases e; rfl) dead6 fresh6 next6
  have stR6 : P.step o { mem := m6, made := k6, stack := [F extendFn L5 4 6], status := .ret none } =
      St m6 k6 (F extendFn L5 4 7) := step_resume rfl
  have stG : P.step o (St m6 k6 (F extendFn L5 4 7)) = St m6 k6 (F extendFn L5 5 0) := step_goto' rfl
  -- `size_ = count`.
  have nhb : ¬(pb = hb) := fun e => hne e.symm
  have v06 : Val m6 (F extendFn L5 5 0) 0 m.next .ptr (.ptr pb off 0) :=
    (mv5 (mv4 (mv2 v0 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)) (by decide) (by omega)
      (by omega)).of_keeps kp6 (by omega) (fun _ _ _ e => by cases e; omega) |>.retarget rfl rfl
  have v66 : Val m6 (F extendFn L5 5 0) 6 b6 u64 (.int ((v.size + values.length : Nat) : Int)) :=
    (mv5 (mv4 (mv2 v6 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)) (by decide) (by omega)
      (by omega)).of_keeps kp6 (by omega) (fun _ _ _ e => by cases e; omega) |>.retarget rfl rfl
  have root6 : m6.Root pb nr := I6.keeps.root pb nr plt nhb root
  obtain ⟨m7, hw7, hs7, rd7, root7, n7, o7⟩ := field_store (k := 16) (ty := u64)
    (v := .int ((v.size + values.length : Nat) : Int)) v06 root6 (by simp [u64_width]; omega) (holds64 (by omega))
  have st7 : P.step o (St m6 k6 (F extendFn L5 5 0)) = St m7 k6 (F extendFn L5 5 1) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v66.operand) hw7)
  have I7 : Inv [(.ptr pb off 0, 32)] (· = hb) m m7 L5 :=
    (I6.weaken (by simp) (by simp)).store (p := .ptr pb off 0) (n := 32) hs7 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width] <;> omega⟩) ⟨_, _, _, rfl⟩
  have stE : P.step o (St m7 k6 (F extendFn L5 5 1)) =
      { mem := m7.release (F extendFn L5 5 1), made := k6, stack := [], status := .ret none } := step_ret_none' rfl
  have R0 := ((((((Reach.one st1).trans R2).step st3).trans R4).step st5a).step st5).trans ⟨n6, hs6⟩
  have R := (((R0.step stR6).step stG).step st7).step stE
  obtain ⟨kF, freshF, deadF, nextF⟩ := I7.release (fr := F extendFn L5 5 1) rfl
  have relF : ∀ b, b < m.next → (m7.release (F extendFn L5 5 1)).blocks b = m7.blocks b :=
    fun b lt => release_low I7.above lt
  obtain ⟨v', hext, rep'⟩ := TbcDs.Vec.extend_rep h.rep 16 values
  obtain ⟨sz', cap'⟩ := extend_shape h.rep hext
  rw [ite_eq_left room] at cap'
  -- The storage, with the values past the size.
  have ha6' : HeapArr m6 hb v'.raw := by
    refine ⟨kp6.own hb (by omega) ha5.own, by rw [kp6.kind hb (by omega)]; exact ha5.heap,
      by rw [(kp6.root hb _ (by omega) ha5.own.root).2.1, ha5.size, cap'], fun i x lt hx => ?_⟩
    have hx' := rep'.2.2 i
    rw [hx] at hx'
    have ax : i32.admits (.int x) = true := by
      by_cases il : i < v.size
      · rw [List.getElem?_append_left (by rw [← h.rep.1]; exact il), ← h.rep.2.2 i] at hx'
        exact (ha.slot i x (by omega) hx'.symm).2
      · have il2 : i - v.size < values.length := by
          rcases Nat.lt_or_ge (i - v.size) values.length with h' | h'
          · exact h'
          · rw [List.getElem?_eq_none (by simp; have := h.rep.1; omega)] at hx'; cases hx'
        rw [List.getElem?_append_right (by have := h.rep.1; omega), ← h.rep.1,
          List.getElem?_eq_getElem il2] at hx'
        cases hx'
        exact read_holds (rv _ il2)
    refine ⟨?_, ax⟩
    by_cases il : i < v.size
    · rw [List.getElem?_append_left (by rw [← h.rep.1]; exact il), ← h.rep.2.2 i] at hx'
      rw [kp6.read hb _ 0 i32 (by omega) fun _ _ _ e => by cases e; rw [i32_width]; exact Or.inr (Or.inl (by omega))]
      exact (ha5.slot i x (by omega) hx'.symm).1
    · have il2 : i - v.size < values.length := by
        rcases Nat.lt_or_ge (i - v.size) values.length with h' | h'
        · exact h'
        · rw [List.getElem?_eq_none (by simp; have := h.rep.1; omega)] at hx'; cases hx'
      rw [List.getElem?_append_right (by have := h.rep.1; omega), ← h.rep.1, List.getElem?_eq_getElem il2] at hx'
      cases hx'
      have := cp6 sb so st hb (0 + v.size * 4) 0 rfl rfl (4 * (i - v.size)) i32 (by rw [i32_width]; omega)
      rw [show 0 + v.size * 4 + 4 * (i - v.size) = 4 * i by omega] at this
      rw [this]; exact rv5 _ il2
  have haF : HeapArr (m7.release (F extendFn L5 5 1)) hb v'.raw := ha6'.of_eq ((relF hb hlt).trans (o7 hb hne))
  have rpb : ∀ o' ty, o' + ty.width ≤ 16 ∨ 24 ≤ o' → (m7.release (F extendFn L5 5 1)).read (.ptr pb (off + o') 0) ty =
      m.read (.ptr pb (off + o') 0) ty := by
    intro o' ty ho
    have := ty.width_pos
    rw [read_of_block_eq (relF pb plt), read_store_disjoint hs7 (fun _ _ _ _ _ e e' => by
      cases e; cases e'; simp only [u64_width]; omega), I6.keeps.read pb _ 0 ty plt nhb (by simp)]
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨v', hext, ⟨rep', ⟨nr, Mem.Root.of_block_eq (relF pb plt) root7, fits⟩,
    ⟨q0, by have := rpb 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; rw [this]; exact rq0, adq0⟩,
    ⟨.ptr hb 0 0, by rw [rpb 8 .ptr (by simp [ptr_width])]; exact ri, Or.inr ⟨hb, rfl, hne, haF⟩⟩,
    by rw [read_of_block_eq (relF pb plt), rd7, sz'], by rw [rpb 24 u64 (by simp), cap']; exact h.cap,
    by rw [cap']; exact h.bound⟩, by have := rpb 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; exact this,
    kF.weaken (by simp) (fun b e => by subst e; exact ri), fun e => absurd e (List.ne_nil_of_length_pos npos),
    Or.inl ⟨room, fun hb' => by unfold Owns; rw [rpb 8 .ptr (by simp [ptr_width])], deadF⟩, freshF, nextF⟩,
    fun _ _ _ e => by cases e⟩

set_option maxHeartbeats 16000000 in
/-- Without room: `grownCapacity(count)`, `allocate`, `copy(values.data(), values.size(), storage + size_)`,
`relocate(items_, size_, storage)`, `deallocate(items_, capacity_)`, then the fields. -/
theorem ext_grow (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_c : P.find copyFn.name = some copyFn)
    (found_s : P.find sizeFn_3.name = some sizeFn_3) (found_dt : P.find dataFn_3.name = some dataFn_3)
    {pb off : Nat} {v : TbcDs.Vec Int} {l values : List Int} {sb so : Nat} {st : Tag} {m M : Mem} {L : List Nat}
    {o : Oracle} {k : Nat} {vs : List Value} {sp b4 b6 : Nat}
    (fresh : m.Fresh) (h : VecAt m pb off v l) (small : 4 * values.length ≤ ptrdiffMax) (npos : 0 < values.length)
    (cs : m.CanRead (.ptr sb so st))
    (rv : ∀ i (hi : i < values.length), m.read (.ptr sb (so + 4 * i) st) i32 = some (.int values[i]))
    (full : v.raw.cap < v.size + values.length)
    (I : Inv [] (fun _ => False) m M L)
    (v0 : Val M (F extendFn L 3 0) 0 m.next .ptr (.ptr pb off 0))
    (v4 : Val M (F extendFn L 3 0) 4 b4 .ptr (.ptr sp 0 0))
    (v6 : Val M (F extendFn L 3 0) 6 b6 u64 (.int ((v.size + values.length : Nat) : Int)))
    (SA : SpanAt M sp (.ptr sb so st) values.length)
    (lk : ∀ y, 11 ≤ y → y < 20 → L[y]? = some (m.next + y))
    (hb4 : m.next + 23 ≤ b4) (hb6 : m.next + 23 ≤ b6) (hsp : m.next + 23 ≤ sp) (lt4 : b4 < M.next) (lt6 : b6 < M.next)
    (ltsp : sp < M.next) :
    Fin P o (St M k (F extendFn L 3 0)) (fun r m' => ExtendPost pb off v l values m vs r m' ∧
      (TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length) ≤ maxCount → Granted o r)) := by
  have plt := h.lt fresh
  obtain ⟨nr, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨q0, rq0, adq0⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  have slt : sb < m.next := fresh.lt_of_canRead cs
  have nlt : values.length < 2 ^ 61 := by simp only [ptrdiffMax] at small; omega
  have hn := I.next
  let g := TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length)
  have gge : v.size + values.length ≤ g := TbcDs.Vec.grown_ge _ _ _
  have glt : g < 2 ^ 63 := by simp only [g, TbcDs.Vec.grown]; omega
  have rdI : ∀ (mm : Mem) (H LL : List Nat), Inv [] (fun _ => False) m mm (H ++ LL) → ∀ b o t ty, b < m.next →
      mm.read (.ptr b o t) ty = m.read (.ptr b o t) ty := fun mm H LL I b o t ty lt => I.keeps.read b o t ty lt id (by simp)
  have rootI : ∀ (mm : Mem) (H LL : List Nat), Inv [] (fun _ => False) m mm (H ++ LL) → mm.Root pb nr :=
    fun mm H LL I => I.keeps.root pb nr plt id root
  -- `live 11`, `grownCapacity(count)` into it.
  obtain ⟨m1, st1, sl11, I1, n1, e1⟩ := hlive (P := P) (o := o) (k := k) (fn := extendFn) (H := []) (b := 3)
    (i := 0) (x := 11) (ty := u64) I rfl (lk 11 (by decide) (by decide)) rfl
  generalize hL1 : L.set 11 M.next = L1 at st1 sl11 I1
  have g1 : ∀ y, y ≠ 11 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F extendFn L1 3 1) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v61 : Val m1 (F extendFn L1 3 1) 6 b6 u64 (.int ((v.size + values.length : Nat) : Int)) :=
    vmv v6 (g1 6 (by decide)) (e1 _ (by omega) (by omega))
  obtain ⟨m2', m2, k2, R2, I2, v11, K2, nx2', nx2, o2⟩ := hcall (P := P) (o := o) (k := k) (fn := extendFn) (H := [])
    (b := 3) (i := 1) (x := 11) (ty := u64) (f := grownCapacityFn) (U := .int g)
    (vs := [.ptr pb off 0, .int ((v.size + values.length : Nat) : Int)]) I1 sl11 (by omega) (by omega) rfl
    (by simp only [Mem.operands, v01.operand, v61.operand, Res.ok_bind, Res.pure_eq])
    found_g (grow_correct P pb off v.raw.cap (v.size + values.length))
    ⟨I1.fresh, rfl, ⟨nr, rootI _ [] _ I1, fits⟩, by rw [rdI _ [] _ I1 _ _ _ _ plt]; exact h.cap, by omega, by omega⟩
    (fun r m' hp => growPost_val hp) (holds64 (by omega))
  have mv2 : ∀ {y c ty w}, Val M (F extendFn L 3 0) y c ty w → y ≠ 11 → c < M.next → c ≠ m.next + 11 →
      Val m2 (F extendFn L1 3 2) y c ty w := fun hv ne lt c11 =>
    vmv (vmvK (b' := 3) (i' := 1) (vmv (b' := 3) (i' := 1) hv (g1 _ ne) (e1 _ c11 (by omega))) rfl K2 (by omega)) rfl
      (o2 _ (by omega))
  -- `live 12`, `allocate(capacity)` into it.
  obtain ⟨m3, st3, sl12, I3, n3, e3⟩ := hlive (P := P) (o := o) (k := k2) (fn := extendFn) (H := []) (b := 3)
    (i := 2) (x := 12) (ty := .ptr) I2 rfl (by rw [g1 12 (by decide)]; exact lk 12 (by decide) (by decide)) rfl
  generalize hL3 : L1.set 12 m2.next = L3 at st3 sl12 I3
  have g3 : ∀ y, y ≠ 12 → L3[y]? = L1[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v03 : Val m3 (F extendFn L3 3 3) 0 m.next .ptr (.ptr pb off 0) :=
    vmv (mv2 v0 (by decide) (by omega) (by omega)) (g3 0 (by decide)) (e3 _ (by omega) (by omega))
  have v113 : Val m3 (F extendFn L3 3 3) 11 M.next u64 (.int g) := vmv v11 (g3 11 (by decide)) (e3 _ (by omega) (by omega))
  obtain ⟨n4, r4, m4, ⟨hp4, granted⟩, ha4⟩ := call_rule_oracle (o := o) (s := St m3 k2 (F extendFn L3 3 3))
    (dest := some (.var 12)) (valloc_oracle P nf found_a2 pb off g) rfl rfl rfl
    (by simp only [Mem.operands, v03.operand, v113.operand, Res.ok_bind, Res.pure_eq]) found_a
    ⟨I3.fresh, rfl, ⟨nr, rootI _ [] _ I3, by omega⟩, ⟨q0, by rw [rdI _ [] _ I3 _ _ _ _ plt]; exact rq0, adq0⟩, by omega⟩
  have R3 := ((Reach.one st1).trans R2).step st3
  cases r4 with
  | trap => exact hp4.elim
  | unwind e =>
    -- The allocation threw: it unwinds out of `extend`.
    obtain ⟨he, ld⟩ := hp4
    have hs4 := ha4.unwind_eq
    rw [unwindInto_out rfl] at hs4
    have I4 : Inv [] (fun _ => False) m m4 L3 := I3.loadsP ld
    obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := F extendFn L3 3 3) rfl
    refine (R3.trans ⟨n4, hs4⟩).done (r := .unwind e) ⟨rfl, rfl⟩ ⟨⟨full, ?_, h.of_keepsAll kF.all fresh, kF.all, freshF,
      deadF, nextF⟩, granted⟩
    rcases he with ⟨he, big⟩ | ⟨he, ok⟩
    · exact Or.inr ⟨he, big⟩
    · exact Or.inl ⟨he, ok⟩
  | ret rv4 =>
  cases rv4 with
  | none => exact hp4.elim
  | some w4 =>
  obtain ⟨cm, al⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  obtain ⟨hbN, -, rfl, -, -⟩ := al.result
  obtain ⟨I4, leN, ltN, blkN, hnN⟩ := Inv.allocV I3 al
  have nx4 := al.next
  obtain ⟨m5, hw5, v12, o5, n5, f5, a5⟩ := (sl12.of_keepsOut (KeepsOut.of_all (rs := []) (own := fun _ => False)
    al.keeps) (by omega) id).store (v := .ptr hbN 0 0) rfl
  have stR4 : P.step o { mem := m4, made := k4, stack := [F extendFn L3 3 3], status := .ret (some (.ptr hbN 0 0)) } =
      St m5 k4 (F extendFn L3 3 4) := step_resume_some rfl hw5
  have I5 : Inv [] (fun _ => False) m m5 ([hbN] ++ L3) := I4.local_ (fun b lt => o5 b (by omega)) (f5 I4.fresh) a5 (by omega)
  have stG : P.step o (St m5 k4 (F extendFn L3 3 4)) = St m5 k4 (F extendFn L3 6 0) := step_goto' rfl
  have R5 := ((R3.trans ⟨n4, hs4⟩).step stR4).step stG
  have mv5 : ∀ {y c ty w bb ii}, Val m3 (F extendFn L3 bb ii) y c ty w → c < m3.next → c ≠ m2.next →
      Val m5 (F extendFn L3 6 0) y c ty w := fun hv lt ne =>
    vmv (vmvK (b' := 6) (i' := 0) hv rfl al.keeps lt) rfl (o5 _ ne)
  have bN5 : m5.blocks hbN = Blk.fresh .heap (4 * g) := by rw [o5 _ (by omega), blkN]
  have own5 : m5.Own hbN := ⟨by rw [bN5]; rfl, by rw [bN5]; rfl⟩
  have lk3 : ∀ y, 13 ≤ y → y < 20 → L3[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g3 y (by omega), g1 y (by omega)]; exact lk y (by omega) h2
  have v05 := mv5 v03 (by omega) (by omega)
  have v45 := mv5 (vmv (b' := 3) (i' := 3) (mv2 v4 (by decide) (by omega) (by omega)) (g3 4 (by decide))
    (e3 _ (by omega) (by omega))) (by omega) (by omega)
  have v65 := mv5 (vmv (b' := 3) (i' := 3) (mv2 v6 (by decide) (by omega) (by omega)) (g3 6 (by decide))
    (e3 _ (by omega) (by omega))) (by omega) (by omega)
  have v115 := mv5 v113 (by omega) (by omega)
  have v125 : Val m5 (F extendFn L3 6 0) 12 m2.next .ptr (.ptr hbN 0 0) := v12.retarget rfl rfl
  have SA5 : SpanAt m5 sp (.ptr sb so st) values.length := by
    have a := ((SA.of_eq (e1 _ (by omega) (by omega))).of_all K2 (by omega)).of_eq (o2 _ (by omega))
    exact ((a.of_eq (e3 _ (by omega) (by omega))).of_all al.keeps (by omega)).of_eq (o5 _ (by omega))
  -- `live 13`, `values.data()` into it.
  obtain ⟨m6, st6, sl13, I6, n6, e6⟩ := hlive (P := P) (o := o) (k := k4) (fn := extendFn) (H := [hbN]) (b := 6)
    (i := 0) (x := 13) (ty := .ptr) I5 rfl (lk3 13 (by decide) (by decide)) rfl
  generalize hL6 : L3.set 13 m5.next = L6 at st6 sl13 I6
  have g6 : ∀ y, y ≠ 13 → L6[y]? = L3[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have v46 : Val m6 (F extendFn L6 6 1) 4 b4 .ptr (.ptr sp 0 0) := vmv v45 (g6 4 (by decide)) (e6 _ (by omega) (by omega))
  obtain ⟨m7', m7, k7, R7, I7, v13, K7, nx7', nx7, o7⟩ := hcall (P := P) (o := o) (k := k4) (fn := extendFn) (H := [hbN])
    (b := 6) (i := 1) (x := 13) (ty := .ptr) (f := dataFn_3) (U := .ptr sb so st) (vs := [.ptr sp 0 0]) I6 sl13
    (by omega) (by omega) rfl (by simp only [Mem.operands, v46.operand, Res.ok_bind, Res.pure_eq]) found_dt
    (spanData_correct P (.ptr sp 0 0) (.ptr sb so st) values.length)
    ((SA5.of_eq (e6 _ (by omega) (by omega))).pre I6.fresh) (fun r m' hp => dataPost_val hp) rfl
  have mv7 : ∀ {y c ty w}, Val m5 (F extendFn L3 6 0) y c ty w → y ≠ 13 → c < m5.next → c ≠ m.next + 13 →
      Val m7 (F extendFn L6 6 2) y c ty w := fun hv ne lt c13 =>
    vmv (vmvK (b' := 6) (i' := 1) (vmv (b' := 6) (i' := 1) hv (g6 _ ne) (e6 _ c13 (by omega))) rfl K7 (by omega)) rfl
      (o7 _ (by omega))
  have SA7 : SpanAt m7 sp (.ptr sb so st) values.length :=
    ((SA5.of_eq (e6 _ (by omega) (by omega))).of_all K7 (by omega)).of_eq (o7 _ (by omega))
  -- `live 14`, `values.size()` into it.
  obtain ⟨m8, st8, sl14, I8, n8, e8⟩ := hlive (P := P) (o := o) (k := k7) (fn := extendFn) (H := [hbN]) (b := 6)
    (i := 2) (x := 14) (ty := u64) I7 rfl (by rw [g6 14 (by decide)]; exact lk3 14 (by decide) (by decide)) rfl
  generalize hL8 : L6.set 14 m7.next = L8 at st8 sl14 I8
  have g8 : ∀ y, y ≠ 14 → L8[y]? = L6[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
  have v48 : Val m8 (F extendFn L8 6 3) 4 b4 .ptr (.ptr sp 0 0) :=
    vmv (mv7 v45 (by decide) (by omega) (by omega)) (g8 4 (by decide)) (e8 _ (by omega) (by omega))
  obtain ⟨m9', m9, k9, R9, I9, v14, K9, nx9', nx9, o9⟩ := hcall (P := P) (o := o) (k := k7) (fn := extendFn) (H := [hbN])
    (b := 6) (i := 3) (x := 14) (ty := u64) (f := sizeFn_3) (U := .int values.length) (vs := [.ptr sp 0 0]) I8 sl14
    (by omega) (by omega) rfl (by simp only [Mem.operands, v48.operand, Res.ok_bind, Res.pure_eq]) found_s
    (spanSize_correct P (.ptr sp 0 0) (.ptr sb so st) values.length)
    ((SA7.of_eq (e8 _ (by omega) (by omega))).pre I8.fresh) (fun r m' hp => sizePost_val hp) (holds64 (by omega))
  have mv9 : ∀ {y c ty w}, Val m7 (F extendFn L6 6 2) y c ty w → y ≠ 14 → c < m7.next → c ≠ m.next + 14 →
      Val m9 (F extendFn L8 6 4) y c ty w := fun hv ne lt c14 =>
    vmv (vmvK (b' := 6) (i' := 3) (vmv (b' := 6) (i' := 3) hv (g8 _ ne) (e8 _ c14 (by omega))) rfl K9 (by omega)) rfl
      (o9 _ (by omega))
  -- `live 15`, `storage + size_` into it.
  have l815 : L8[15]? = some (m.next + 15) := by rw [g8 15 (by decide), g6 15 (by decide)]; exact lk3 15 (by decide) (by decide)
  obtain ⟨m10a, st10a, sl15, I10a, n10a, e10a⟩ := hlive (P := P) (o := o) (k := k9) (fn := extendFn) (H := [hbN]) (b := 6)
    (i := 4) (x := 15) (ty := .ptr) I9 rfl l815 rfl
  generalize hL10 : L8.set 15 m9.next = L10 at st10a sl15 I10a
  have g10 : ∀ y, y ≠ 15 → L10[y]? = L8[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have mv10 : ∀ {y c ty w}, Val m5 (F extendFn L3 6 0) y c ty w → y ≠ 13 → y ≠ 14 → y ≠ 15 → c < m5.next →
      c ≠ m.next + 13 → c ≠ m.next + 14 → c ≠ m.next + 15 → Val m10a (F extendFn L10 6 5) y c ty w :=
    fun hv n13 n14 n15 lt c13 c14 c15 => vmv (mv9 (mv7 hv n13 lt c13) n14 (by omega) c14) (g10 _ n15)
      (e10a _ c15 (by omega))
  have v010 := mv10 v05 (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
  have v1210 := mv10 v125 (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
  -- The new block, reached only through its root, of `4 * capacity` bytes, up to here.
  have haF5 : HeapArr m5 hbN (TbcDs.Raw.fresh g) := ⟨own5, by rw [bN5]; rfl, by rw [bN5]; rfl, fun i x lt hx => by cases hx⟩
  have haF10 : HeapArr m10a hbN (TbcDs.Raw.fresh g) := by
    have a := haF5.of_eq (e6 _ (by omega) (by omega))
    have b := (a.of_keeps (K7 .null 0) (by omega) (fun _ _ _ e => by cases e)).of_eq (o7 _ (by omega))
    have c := b.of_eq (e8 _ (by omega) (by omega))
    have d := (c.of_keeps (K9 .null 0) (by omega) (fun _ _ _ e => by cases e)).of_eq (o9 _ (by omega))
    exact d.of_eq (e10a _ (by omega) (by omega))
  have own10 := haF10.own
  obtain ⟨m10b, opS, hlS, -, nxS, -, -⟩ := operand_field (k := 16) v010.loc v010.own v010.read
    ((rootI _ [hbN] _ I10a).canRead off) (by rw [rdI _ [hbN] _ I10a _ _ _ _ plt]; exact h.size)
  have off10 : m10b.offset (.ptr hbN 0 0) (v.size : Int) 4 = .ok (.ptr hbN (0 + v.size * 4) 0) := by
    have al10 : (m10b.blocks hbN).alive = true := by rw [Mem.Own.load_eq own10 hlS]; exact own10.1
    have sz10 : (m10b.blocks hbN).size = 4 * g := by rw [Mem.Own.load_eq own10 hlS, haF10.size]; rfl
    exact offset_scaled _ 4 al10 (by rw [sz10]; omega)
  obtain ⟨m10, st10, I10, v15, n10, o10⟩ := hassign (P := P) (o := o) (k := k9) (fn := extendFn) (H := [hbN]) (b := 6)
    (i := 5) (x := 15) (ty := .ptr) (m := m10a) (I10a.load hlS) (sl15.of_load hlS) (by omega) rfl
    (rvalue_offset' v1210.operand (int_of_operand opS) off10) rfl
  have mv11 : ∀ {y c ty w}, Val m9 (F extendFn L8 6 4) y c ty w → y ≠ 15 → c < m9.next → c ≠ m.next + 15 →
      Val m10 (F extendFn L10 6 6) y c ty w := fun hv ne lt c15 =>
    vmv (((vmv (b' := 6) (i' := 5) hv (g10 _ ne) (e10a _ c15 (by omega))).of_load hlS)) rfl (o10 _ (by omega))
  have haF10' : HeapArr m10 hbN (TbcDs.Raw.fresh g) :=
    haF10.of_eq ((o10 _ (by omega)).trans (Mem.Own.load_eq own10 hlS))
  have own10' : m10.Own hbN := haF10'.own
  have root10' : m10.Root hbN (4 * g) := by have := haF10'.own.root; rwa [haF10'.size] at this
  -- `copy(values.data(), values.size(), storage + size_)`.
  have v1310 := mv11 (mv9 v13 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)
  have v1410 := mv11 v14 (by decide) (by omega) (by omega)
  have ev10 : m10.operands (F extendFn L10 6 6) [.copy (.var 13), .copy (.var 14), .copy (.var 15)] =
      .ok (m10, [.ptr sb so st, .int values.length, .ptr hbN (0 + v.size * 4) 0]) := by
    simp only [Mem.operands, v1310.operand, v1410.operand, v15.operand, Res.ok_bind, Res.pure_eq]
  have rv10 := ints_keep (L := [hbN] ++ L10) I10 slt rv
  have preC : CopyPre (.ptr sb so st) (.ptr hbN (0 + v.size * 4) 0) values.length m10
      [.ptr sb so st, .int values.length, .ptr hbN (0 + v.size * 4) 0] :=
    ⟨I10.fresh, rfl, rfl, rfl, by omega, fun _ => ⟨sb, so, st, hbN, 0 + v.size * 4, 0, rfl, rfl,
      I10.keeps.can sb so st slt id (by simp) cs, Mem.Root.canWrite root10' _, ints_fit npos rv10,
      by rw [root10'.2.1]; omega, fun e => by omega⟩⟩
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := call_rule (o := o) (s := St m10 k9 (F extendFn L10 6 6)) (dest := none)
    (copy_correct P nm (.ptr sb so st) (.ptr hbN (0 + v.size * 4) 0) values.length) rfl rfl rfl ev10 found_c preC
  cases r11 with
  | trap => exact hp11.elim
  | unwind _ => exact hp11.elim
  | ret rv11 =>
  cases rv11 with
  | some _ => exact hp11.elim
  | none =>
  obtain ⟨k11, hs11⟩ := ha11.ret_ex
  obtain ⟨cp11, kp11, wr11, fresh11, dead11, next11⟩ := hp11
  have I11 : Inv [] (fun _ => False) m m11 ([hbN] ++ L10) :=
    I10.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (kp11.mono (by omega))
      fun _ _ _ e => by cases e; omega) (fun b lt d => kp11.dead b lt d) dead11 fresh11 next11
  have stR11 : P.step o { mem := m11, made := k11, stack := [F extendFn L10 6 6], status := .ret none } =
      St m11 k11 (F extendFn L10 6 7) := step_resume rfl
  have stG8 : P.step o (St m11 k11 (F extendFn L10 6 7)) = St m11 k11 (F extendFn L10 8 0) := step_goto' rfl
  have mv12 : ∀ {y c ty w}, Val m10 (F extendFn L10 6 6) y c ty w → c < m10.next → c ≠ hbN →
      Val m11 (F extendFn L10 8 0) y c ty w := fun hv lt ne =>
    (hv.of_keeps kp11 lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  -- The new block, with the values copied past the size.
  let rawC : TbcDs.Raw Int := { cap := g, slot := fun j => if v.size ≤ j then values[j - v.size]? else none }
  have haC : HeapArr m11 hbN rawC := by
    refine ⟨kp11.own hbN (by omega) own10', by rw [kp11.kind hbN (by omega)]; exact haF10'.heap,
      by rw [(kp11.root hbN _ (by omega) root10').2.1], fun i x lt hx => ?_⟩
    have hx' : (if v.size ≤ i then values[i - v.size]? else none) = some x := hx
    by_cases il : v.size ≤ i
    · rw [ite_eq_left il] at hx'
      have il2 : i - v.size < values.length := by
        rcases Nat.lt_or_ge (i - v.size) values.length with h' | h'
        · exact h'
        · rw [List.getElem?_eq_none h'] at hx'; cases hx'
      rw [List.getElem?_eq_getElem il2] at hx'
      cases hx'
      have := cp11 sb so st hbN (0 + v.size * 4) 0 rfl rfl (4 * (i - v.size)) i32 (by rw [i32_width]; omega)
      rw [show 0 + v.size * 4 + 4 * (i - v.size) = 4 * i by omega] at this
      rw [this]
      exact ⟨rv10 _ il2, read_holds (rv10 _ il2)⟩
    · rw [ite_eq_right il] at hx'; cases hx'
  have lk10 : ∀ y, 16 ≤ y → y < 20 → L10[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g10 y (by omega), g8 y (by omega), g6 y (by omega)]; exact lk3 y (by omega) h2
  have v011 := mv12 (mv11 (mv9 (mv7 v05 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)) (by decide)
    (by omega) (by omega)) (by omega) (by omega)
  have v611 := mv12 (mv11 (mv9 (mv7 v65 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)) (by decide)
    (by omega) (by omega)) (by omega) (by omega)
  have v1111 := mv12 (mv11 (mv9 (mv7 v115 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)) (by decide)
    (by omega) (by omega)) (by omega) (by omega)
  have v1211 := mv12 (mv11 (mv9 (mv7 v125 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)) (by decide)
    (by omega) (by omega)) (by omega) (by omega)
  have R11 := (((((((((R5.step st6).trans R7).step st8).trans R9).step st10a).step st10).trans ⟨n11, hs11⟩).step stR11).step
    stG8)
  have canI : ∀ (mm : Mem) (LL : List Nat), Inv [] (fun _ => False) m mm ([hbN] ++ LL) → mm.CanRead (.ptr pb off 0) :=
    fun mm LL I => (rootI mm [hbN] LL I).canRead off
  have adit : MemTy.ptr.admits it = true := by rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -⟩ <;> rfl
  -- `live 16`, `items_` into it.
  obtain ⟨m12a, st12a, sl16, I12a, n12a, e12a⟩ := hlive (P := P) (o := o) (k := k11) (fn := extendFn) (H := [hbN])
    (b := 8) (i := 0) (x := 16) (ty := .ptr) I11 rfl (lk10 16 (by decide) (by decide)) rfl
  generalize hL12 : L10.set 16 m11.next = L12 at st12a sl16 I12a
  have g12 : ∀ y, y ≠ 16 → L12[y]? = L10[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
  have v012a : Val m12a (F extendFn L12 8 1) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v011 (g12 0 (by decide)) (e12a _ (by omega) (by omega))
  obtain ⟨m12b, opI, hlI, -, nxI, -, -⟩ := operand_field (k := 8) v012a.loc v012a.own v012a.read (canI _ _ I12a)
    (by rw [rdI _ [hbN] _ I12a _ _ _ _ plt]; exact ri)
  obtain ⟨m12, st12, I12, v16, n12, o12⟩ := hassign (P := P) (o := o) (k := k11) (fn := extendFn) (H := [hbN]) (b := 8)
    (i := 1) (x := 16) (ty := .ptr) (m := m12a) (I12a.load hlI) (sl16.of_load hlI) (by omega) rfl (rvalue_use opI) adit
  have mv13 : ∀ {y c ty w}, Val m11 (F extendFn L10 8 0) y c ty w → y ≠ 16 → c < m11.next → c ≠ m.next + 16 →
      Val m12 (F extendFn L12 8 2) y c ty w := fun hv ne lt c16 =>
    vmv (((vmv (b' := 8) (i' := 1) hv (g12 _ ne) (e12a _ c16 (by omega))).of_load hlI)) rfl (o12 _ (by omega))
  have haC12 : HeapArr m12 hbN rawC :=
    ((haC.of_eq (e12a _ (by omega) (by omega))).of_eq (Mem.Own.load_eq (haC.of_eq (e12a _ (by omega) (by omega))).own
      hlI)).of_eq (o12 _ (by omega))
  -- `live 17`, `size_` into it.
  obtain ⟨m13a, st13a, sl17, I13a, n13a, e13a⟩ := hlive (P := P) (o := o) (k := k11) (fn := extendFn) (H := [hbN])
    (b := 8) (i := 2) (x := 17) (ty := u64) I12 rfl (by rw [g12 17 (by decide)]; exact lk10 17 (by decide) (by decide)) rfl
  generalize hL13 : L12.set 17 m12.next = L13 at st13a sl17 I13a
  have g13 : ∀ y, y ≠ 17 → L13[y]? = L12[y]? := fun y ne => by rw [← hL13, List.getElem?_set_ne (Ne.symm ne)]
  have v013a : Val m13a (F extendFn L13 8 3) 0 m.next .ptr (.ptr pb off 0) :=
    vmv (mv13 v011 (by decide) (by omega) (by omega)) (g13 0 (by decide)) (e13a _ (by omega) (by omega))
  obtain ⟨m13b, opZ, hlZ, -, nxZ, -, -⟩ := operand_field (k := 16) v013a.loc v013a.own v013a.read (canI _ _ I13a)
    (by rw [rdI _ [hbN] _ I13a _ _ _ _ plt]; exact h.size)
  obtain ⟨m13, st13, I13, v17, n13, o13⟩ := hassign (P := P) (o := o) (k := k11) (fn := extendFn) (H := [hbN]) (b := 8)
    (i := 3) (x := 17) (ty := u64) (m := m13a) (I13a.load hlZ) (sl17.of_load hlZ) (by omega) rfl (rvalue_use opZ)
    (holds64 (by omega))
  have mv14 : ∀ {y c ty w}, Val m12 (F extendFn L12 8 2) y c ty w → y ≠ 17 → c < m12.next → c ≠ m.next + 17 →
      Val m13 (F extendFn L13 8 4) y c ty w := fun hv ne lt c17 =>
    vmv (((vmv (b' := 8) (i' := 3) hv (g13 _ ne) (e13a _ c17 (by omega))).of_load hlZ)) rfl (o13 _ (by omega))
  have haC13 : HeapArr m13 hbN rawC :=
    ((haC12.of_eq (e13a _ (by omega) (by omega))).of_eq (Mem.Own.load_eq (haC12.of_eq (e13a _ (by omega) (by omega))).own
      hlZ)).of_eq (o13 _ (by omega))
  -- `live 18`, `tbc::raw(storage)` into it.
  obtain ⟨m14a, st14a, sl18, I14a, n14a, e14a⟩ := hlive (P := P) (o := o) (k := k11) (fn := extendFn) (H := [hbN])
    (b := 8) (i := 4) (x := 18) (ty := .ptr) I13 rfl
    (by rw [g13 18 (by decide), g12 18 (by decide)]; exact lk10 18 (by decide) (by decide)) rfl
  generalize hL14 : L13.set 18 m13.next = L14 at st14a sl18 I14a
  have g14 : ∀ y, y ≠ 18 → L14[y]? = L13[y]? := fun y ne => by rw [← hL14, List.getElem?_set_ne (Ne.symm ne)]
  have v1214a : Val m14a (F extendFn L14 8 5) 12 m2.next .ptr (.ptr hbN 0 0) :=
    vmv (mv14 (mv13 v1211 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)) (g14 12 (by decide))
      (e14a _ (by omega) (by omega))
  obtain ⟨m14', m14, k14, R14, I14, v18, K14, nx14', nx14, o14⟩ := hcall (P := P) (o := o) (k := k11) (fn := extendFn)
    (H := [hbN]) (b := 8) (i := 5) (x := 18) (ty := .ptr) (f := rawFn) (U := .ptr hbN 0 0) (vs := [.ptr hbN 0 0]) I14a sl18
    (by omega) (by omega) rfl (by simp only [Mem.operands, v1214a.operand, Res.ok_bind, Res.pure_eq]) found_r
    (raw_correct P (.ptr hbN 0 0)) ⟨I14a.fresh, rfl, rfl⟩
    (fun r m' hp => by
      rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
      obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩) rfl
  have mv15 : ∀ {y c ty w}, Val m13 (F extendFn L13 8 4) y c ty w → y ≠ 18 → c < m13.next → c ≠ m.next + 18 →
      Val m14 (F extendFn L14 8 6) y c ty w := fun hv ne lt c18 =>
    vmv (vmvK (b' := 8) (i' := 5) (vmv (b' := 8) (i' := 5) hv (g14 _ ne) (e14a _ c18 (by omega))) rfl K14 (by omega)) rfl
      (o14 _ (by omega))
  have haC14 : HeapArr m14 hbN rawC :=
    (((haC13.of_eq (e14a _ (by omega) (by omega))).of_keeps (K14 .null 0) (by omega) (fun _ _ _ e => by cases e)).of_eq
      (o14 _ (by omega)))
  -- `relocate(items_, size_, storage)`.
  have v1614 := mv15 (mv14 v16 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)
  have v1714 := mv15 v17 (by decide) (by omega) (by omega)
  have ev14 : m14.operands (F extendFn L14 8 6) [.copy (.var 16), .copy (.var 17), .copy (.var 18)] =
      .ok (m14, [it, .int v.size, .ptr hbN 0 0]) := by
    simp only [Mem.operands, v1614.operand, v1714.operand, v18.operand, Res.ok_bind, Res.pure_eq]
  have preR : RelocPre it (.ptr hbN 0 0) v.size m14 [it, .int v.size, .ptr hbN 0 0] := by
    refine ⟨I14.fresh, rfl, adit, rfl, by omega, fun pos => ?_⟩
    rcases hi with ⟨rfl, c0⟩ | ⟨hbO, rfl, ne, ha⟩
    · omega
    · have ha14 : HeapArr m14 hbO v.raw := ha.of_keepsOut I14.keeps (ha.lt fresh) id (by simp)
      have hON : hbO ≠ hbN := by have := ha.lt fresh; omega
      exact ⟨hbO, 0, 0, hbN, 0, 0, rfl, rfl, hON, ha14.own.root.canRead 0, Mem.Root.canWrite haC14.own.root 0,
        by rw [ha14.size]; omega, by rw [haC14.size]; show 0 + 4 * v.size ≤ 4 * g; omega⟩
  obtain ⟨n15, r15, m15, hp15, ha15⟩ := call_rule (o := o) (s := St m14 k14 (F extendFn L14 8 6)) (dest := none)
    (reloc_correct P nm it (.ptr hbN 0 0) v.size) rfl rfl rfl ev14 found_l preR
  cases r15 with
  | trap => exact hp15.elim
  | unwind _ => exact hp15.elim
  | ret rv15 =>
  cases rv15 with
  | some _ => exact hp15.elim
  | none =>
  obtain ⟨k15, hs15⟩ := ha15.ret_ex
  obtain ⟨cp15, kr15, wr15, fresh15, dead15, next15⟩ := hp15
  have I15 : Inv [] (fun _ => False) m m15 ([hbN] ++ L14) :=
    I14.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (kr15.mono (by omega))
      fun _ _ _ e => by cases e; omega) (fun b lt d => kr15.dead b lt d) dead15 fresh15 next15
  have stR15 : P.step o { mem := m15, made := k15, stack := [F extendFn L14 8 6], status := .ret none } =
      St m15 k15 (F extendFn L14 8 7) := step_resume rfl
  have mv16 : ∀ {y c ty w}, Val m14 (F extendFn L14 8 6) y c ty w → c < m14.next → c ≠ hbN →
      Val m15 (F extendFn L14 8 7) y c ty w := fun hv lt ne =>
    (hv.of_keeps kr15 lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  -- The model's storage, which the new block now holds.
  obtain ⟨v', hext, rep'⟩ := TbcDs.Vec.extend_rep h.rep 16 values
  obtain ⟨sz', cap'⟩ := extend_shape h.rep hext
  rw [ite_eq_right (by omega)] at cap'
  have haN15 : HeapArr m15 hbN v'.raw := by
    refine ⟨kr15.own hbN (by omega) haC14.own, by rw [kr15.kind hbN (by omega)]; exact haC14.heap,
      by rw [(kr15.root hbN _ (by omega) haC14.own.root).2.1, haC14.size, cap'], fun i x lt hx => ?_⟩
    have hx' := rep'.2.2 i
    rw [hx] at hx'
    by_cases il : i < v.size
    · rw [List.getElem?_append_left (by rw [← h.rep.1]; exact il), ← h.rep.2.2 i] at hx'
      rcases hi with ⟨rfl, c0⟩ | ⟨hbO, rfl, ne, ha⟩
      · omega
      · have ha14 : HeapArr m14 hbO v.raw := ha.of_keepsOut I14.keeps (ha.lt fresh) id (by simp)
        obtain ⟨rx, ax⟩ := ha14.slot i x (by omega) hx'.symm
        refine ⟨?_, ax⟩
        have := cp15 hbO 0 0 hbN 0 0 rfl rfl (4 * i) i32 (by rw [i32_width]; omega)
        simp only [Nat.zero_add] at this
        rw [this]; exact rx
    · have il2 : i - v.size < values.length := by
        rcases Nat.lt_or_ge (i - v.size) values.length with h' | h'
        · exact h'
        · rw [List.getElem?_eq_none (by simp; have := h.rep.1; omega)] at hx'; cases hx'
      rw [List.getElem?_append_right (by have := h.rep.1; omega), ← h.rep.1] at hx'
      have hc : rawC.slot i = some x := by
        show (if v.size ≤ i then values[i - v.size]? else none) = some x
        rw [ite_eq_left (by omega)]; exact hx'.symm
      obtain ⟨rx, ax⟩ := haC14.slot i x (by show i < g; omega) hc
      refine ⟨?_, ax⟩
      rw [kr15.read hbN _ 0 i32 (by omega) fun _ _ _ e => by cases e; rw [i32_width]; exact Or.inr (Or.inr (by omega))]
      exact rx
  -- `deallocate(items_, capacity_)`.
  have v015 := mv16 (mv15 (mv14 (mv13 v011 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega))
    (by decide) (by omega) (by omega)) (by omega) (by omega)
  obtain ⟨m15a, opA, hlA, -, nxA, -, -⟩ := operand_field (k := 8) v015.loc v015.own v015.read (canI _ _ I15)
    (by rw [rdI _ [hbN] _ I15 _ _ _ _ plt]; exact ri)
  obtain ⟨m15b, opB, hlB, -, nxB, -, -⟩ := operand_field (k := 24) (v015.of_load hlA).loc (v015.of_load hlA).own
    (v015.of_load hlA).read (canI _ _ (I15.load hlA)) (by rw [rdI _ [hbN] _ (I15.load hlA) _ _ _ _ plt]; exact h.cap)
  have ev15 : m15.operands (F extendFn L14 8 7) [.copy (.var 0), .copy (.«at» 0 8 .ptr), .copy (.«at» 0 24 u64)] =
      .ok (m15b, [.ptr pb off 0, it, .int v.raw.cap]) := by
    simp only [Mem.operands, v015.operand, opA, opB, Res.ok_bind, Res.pure_eq]
  have IB : Inv [] (fun _ => False) m m15b ([hbN] ++ L14) := (I15.load hlA).load hlB
  have preD : DeallocPre pb off it v.raw.cap m15b [.ptr pb off 0, it, .int v.raw.cap] := by
    refine ⟨IB.fresh, rfl, ⟨nr, rootI _ [hbN] _ IB, by omega⟩, ⟨q0, by rw [rdI _ [hbN] _ IB _ _ _ _ plt]; exact rq0,
      adq0⟩, by omega, ?_, ?_⟩
    · rcases hi with ⟨rfl, -⟩ | ⟨hbO, rfl, ne, ha⟩
      · exact Or.inl rfl
      · have haB : HeapArr m15b hbO v.raw := ha.of_keepsOut IB.keeps (ha.lt fresh) id (by simp)
        exact Or.inr ⟨hbO, 0, rfl, haB.heap, Mem.Root.canWrite haB.own.root 0⟩
    · intro hb t e
      rcases hi with ⟨rfl, -⟩ | ⟨hbO, rfl, ne, ha⟩
      · cases e
      · cases e; exact ne
  obtain ⟨n16, r16, m16, hp16, ha16⟩ := call_rule (o := o) (s := St m15 k15 (F extendFn L14 8 7)) (dest := none)
    (dealloc_correct P nfr found_f2 pb off it v.raw.cap) rfl rfl rfl ev15 found_d preD
  cases r16 with
  | trap => exact hp16.elim
  | unwind _ => exact hp16.elim
  | ret rv16 =>
  cases rv16 with
  | some _ => exact hp16.elim
  | none =>
  obtain ⟨k16, hs16⟩ := ha16.ret_ex
  obtain ⟨kd16, freed16, fresh16, dead16, next16⟩ := hp16
  have gone_owns : ∀ b, Gone it b → Owns m pb off b := fun b gn => by
    obtain ⟨o', t, e⟩ := gn
    rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, -⟩
    · cases e
    · cases e; exact ri
  have ngl : ∀ b, m.next ≤ b → ¬Gone it b := fun b le gn => by
    obtain ⟨_, _, e⟩ := gn
    rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, ha⟩
    · cases e
    · cases e; have := ha.lt fresh; omega
  have I16 : Inv [] (Owns m pb off) m m16 ([hbN] ++ L14) :=
    (IB.weaken (by simp) (by simp)).call (kd16.weaken (by simp) gone_owns) dead16 fresh16 next16
  have stR16 : P.step o { mem := m16, made := k16, stack := [F extendFn L14 8 7], status := .ret none } =
      St m16 k16 (F extendFn L14 8 8) := step_resume rfl
  have mv17 : ∀ {y c ty w}, Val m15 (F extendFn L14 8 7) y c ty w → m.next ≤ c → c < m15.next →
      Val m16 (F extendFn L14 8 8) y c ty w := fun hv le lt =>
    (((hv.of_load hlA).of_load hlB).of_keepsOut kd16 (by omega) (ngl _ le) (by simp)).retarget rfl rfl
  have haN16 : HeapArr m16 hbN v'.raw :=
    ((haN15.of_eq (Mem.Own.load_eq haN15.own hlA)).of_eq (Mem.Own.load_eq (haN15.of_eq (Mem.Own.load_eq haN15.own hlA)).own
      hlB)).of_keepsOut kd16 (by omega) (ngl _ (by omega)) (by simp)
  -- `live 19`, `tbc::raw(storage)` into it.
  obtain ⟨m17a, st17a, sl19, I17a, n17a, e17a⟩ := hlive (P := P) (o := o) (k := k16) (fn := extendFn) (H := [hbN])
    (b := 8) (i := 8) (x := 19) (ty := .ptr) I16 rfl
    (by rw [g14 19 (by decide), g13 19 (by decide), g12 19 (by decide)]; exact lk10 19 (by decide) (by decide)) rfl
  generalize hL17 : L14.set 19 m16.next = L17 at st17a sl19 I17a
  have g17 : ∀ y, y ≠ 19 → L17[y]? = L14[y]? := fun y ne => by rw [← hL17, List.getElem?_set_ne (Ne.symm ne)]
  have mv18 : ∀ {y c ty w}, Val m14 (F extendFn L14 8 6) y c ty w → y ≠ 19 → m.next ≤ c → c < m14.next → c ≠ hbN →
      c ≠ m.next + 19 → Val m17a (F extendFn L17 8 9) y c ty w := fun hv ne le lt nh c19 =>
    vmv (mv17 (mv16 hv lt nh) le (by omega)) (g17 _ ne) (e17a _ c19 (by omega))
  have v1217a := mv18 (mv15 (mv14 (mv13 v1211 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega))
    (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega) (by omega) (by omega)
  obtain ⟨m17', m17, k17, R17, I17, v19, K17, nx17', nx17, o17⟩ := hcall (P := P) (o := o) (k := k16) (fn := extendFn)
    (H := [hbN]) (b := 8) (i := 9) (x := 19) (ty := .ptr) (f := rawFn) (U := .ptr hbN 0 0) (vs := [.ptr hbN 0 0]) I17a
    sl19 (by omega) (by omega) rfl (by simp only [Mem.operands, v1217a.operand, Res.ok_bind, Res.pure_eq]) found_r
    (raw_correct P (.ptr hbN 0 0)) ⟨I17a.fresh, rfl, rfl⟩
    (fun r m' hp => by
      rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
      obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩) rfl
  have mv19 : ∀ {y c ty w}, Val m17a (F extendFn L17 8 9) y c ty w → c < m17a.next → c ≠ m16.next →
      Val m17 (F extendFn L17 8 10) y c ty w := fun hv lt ne =>
    vmv (vmvK (b' := 8) (i' := 9) hv rfl K17 lt) rfl (o17 _ ne)
  have haN17 : HeapArr m17 hbN v'.raw :=
    (((haN16.of_eq (e17a _ (by omega) (by omega))).of_keeps (K17 .null 0) (by omega) (fun _ _ _ e => by cases e)).of_eq
      (o17 _ (by omega)))
  -- `items_ = storage`, `capacity_ = capacity`.
  have v017 := mv19 (mv18 (mv15 (mv14 (mv13 v011 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega))
    (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega) (by omega) (by omega)) (by omega) (by omega)
  have v1117 := mv19 (mv18 (mv15 (mv14 (mv13 v1111 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega))
    (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega) (by omega) (by omega)) (by omega) (by omega)
  have v617 := mv19 (mv18 (mv15 (mv14 (mv13 v611 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega))
    (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega) (by omega) (by omega)) (by omega) (by omega)
  have nown : ¬Owns m pb off pb := fun ow => (h.owns_ne ow).1 rfl
  have root17 : m17.Root pb nr := I17.keeps.root pb nr plt nown root
  obtain ⟨m18, hw18, hs18, rd18, root18, n18, o18⟩ := field_store (k := 8) (ty := .ptr) (v := .ptr hbN 0 0) v017 root17
    (by simp [MemTy.width]; omega) rfl
  have st18 : P.step o (St m17 k17 (F extendFn L17 8 10)) = St m18 k17 (F extendFn L17 8 11) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v19.operand) hw18)
  have I18 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m18 ([hbN] ++ L17) :=
    (I17.weaken (by simp) (by simp)).store (p := .ptr pb off 0) (n := 32) hs18 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width] <;> omega⟩) ⟨_, _, _, rfl⟩
  obtain ⟨m19, hw19, hs19, rd19, root19, n19, o19⟩ := field_store (k := 24) (ty := u64) (v := .int g)
    ((v017.of_block_eq (o18 _ (by omega))).retarget (fr' := F extendFn L17 8 11) rfl rfl) root18
    (by simp [u64_width]; omega) (holds64 (by omega))
  have st19 : P.step o (St m18 k17 (F extendFn L17 8 11)) = St m19 k17 (F extendFn L17 8 12) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use ((v1117.of_block_eq (o18 _ (by omega))).retarget
      (fr' := F extendFn L17 8 11) rfl rfl).operand) hw19)
  have I19 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m19 ([hbN] ++ L17) :=
    I18.store (p := .ptr pb off 0) (n := 32) hs19 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
  have stG5 : P.step o (St m19 k17 (F extendFn L17 8 12)) = St m19 k17 (F extendFn L17 5 0) := step_goto' rfl
  -- `size_ = count`.
  have v019 : Val m19 (F extendFn L17 5 0) 0 m.next .ptr (.ptr pb off 0) :=
    (v017.of_block_eq ((o19 _ (by omega)).trans (o18 _ (by omega)))).retarget rfl rfl
  have v619 : Val m19 (F extendFn L17 5 0) 6 b6 u64 (.int ((v.size + values.length : Nat) : Int)) :=
    (v617.of_block_eq ((o19 _ (by omega)).trans (o18 _ (by omega)))).retarget rfl rfl
  obtain ⟨m20, hw20, hs20, rd20, root20, n20, o20⟩ := field_store (k := 16) (ty := u64)
    (v := .int ((v.size + values.length : Nat) : Int)) v019 root19 (by simp [u64_width]; omega) (holds64 (by omega))
  have st20 : P.step o (St m19 k17 (F extendFn L17 5 0)) = St m20 k17 (F extendFn L17 5 1) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v619.operand) hw20)
  have I20 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m20 ([hbN] ++ L17) :=
    I19.store (p := .ptr pb off 0) (n := 32) hs20 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
  have stE : P.step o (St m20 k17 (F extendFn L17 5 1)) =
      { mem := m20.release (F extendFn L17 5 1), made := k17, stack := [], status := .ret none } := step_ret_none' rfl
  have R15 := (((((((R11.step st12a).step st12).step st13a).step st13).step st14a).trans R14).trans ⟨n15, hs15⟩).step stR15
  have R20 := (((((((R15.trans ⟨n16, hs16⟩).step stR16).step st17a).trans R17).step st18).step st19).step stG5).step st20
  have hnF : hbN ∉ L17 := by
    rw [← hL17, ← hL14, ← hL13, ← hL12]
    exact Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set (by
      rw [← hL10, ← hL8, ← hL6]
      exact Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set hnN (by omega)) (by omega)) (by omega)) (by omega))
      (by omega)) (by omega)) (by omega)
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := I20.release_but (fr := F extendFn L17 5 1) rfl hnF
  have aboveF : ∀ b ∈ (F extendFn L17 5 1).locals, m.next ≤ b := fun b hb => I20.above b (List.mem_cons_of_mem _ hb)
  have relpb : (m20.release (F extendFn L17 5 1)).blocks pb = m20.blocks pb := release_low aboveF plt
  have rpb : ∀ o' ty, o' + ty.width ≤ 8 → (m20.release (F extendFn L17 5 1)).read (.ptr pb (off + o') 0) ty =
      m.read (.ptr pb (off + o') 0) ty := by
    intro o' ty ho
    rw [read_of_block_eq relpb, read_store_disjoint hs20 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width]; omega), read_store_disjoint hs19 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width]; omega), read_store_disjoint hs18 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [ptr_width]; omega), I17.keeps.read pb _ 0 ty plt nown (by simp)]
  have r8F : (m20.release (F extendFn L17 5 1)).read (.ptr pb (off + 8) 0) .ptr = some (.ptr hbN 0 0) := by
    rw [read_of_block_eq relpb, read_store_disjoint hs20 (fun _ _ _ _ _ e e' => by
      cases e; cases e'; simp only [u64_width, ptr_width]; omega), read_store_disjoint hs19 (fun _ _ _ _ _ e e' => by
      cases e; cases e'; simp only [u64_width, ptr_width]; omega)]
    exact rd18
  have r24F : (m20.release (F extendFn L17 5 1)).read (.ptr pb (off + 24) 0) u64 = some (.int g) := by
    rw [read_of_block_eq relpb, read_store_disjoint hs20 (fun _ _ _ _ _ e e' => by
      cases e; cases e'; simp only [u64_width]; omega)]
    exact rd19
  have bN20 : m20.blocks hbN = m17.blocks hbN := by rw [o20 _ (by omega), o19 _ (by omega), o18 _ (by omega)]
  have haF : HeapArr (m20.release (F extendFn L17 5 1)) hbN v'.raw := haN17.of_eq (bF.trans bN20)
  refine (R20.step stE).done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨v', hext, ⟨rep', ⟨nr, Mem.Root.of_block_eq relpb root20, fits⟩,
    ⟨q0, by have := rpb 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; rw [this]; exact rq0, adq0⟩,
    ⟨.ptr hbN 0 0, r8F, Or.inr ⟨hbN, rfl, by omega, haF⟩⟩, by rw [read_of_block_eq relpb, rd20, sz'],
    by rw [r24F, cap'], by rw [cap']; simpa using al.small⟩,
    by have := rpb 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; exact this, kF.weaken (by simp) (by simp),
    fun e => absurd e (List.ne_nil_of_length_pos npos), Or.inr ⟨full, fun hb ow => ?_, fun hb ow => ?_,
      fun b le alv => ?_⟩, freshF, nextF⟩, fun _ _ _ e => by cases e⟩
  · -- The old storage is freed.
    have gn : Gone it hb := by rw [ow] at ri; cases ri; exact ⟨0, 0, rfl⟩
    have ⟨ne, ha⟩ := h.owns_ne ow
    have hlt := ha.lt fresh
    rw [release_low aboveF hlt, o20 _ ne, o19 _ ne, o18 _ ne, o17 _ (by omega)]
    have d17 := (K17 .null 0).dead hb (by omega) (by rw [e17a _ (by omega) (by omega)]; exact freed16 hb gn)
    exact d17
  · have : Owns (m20.release (F extendFn L17 5 1)) pb off hbN := r8F
    unfold Owns at ow this
    rw [this] at ow
    cases ow
    omega
  · by_cases e : b = hbN
    · subst e; exact r8F
    · rw [deadF b le e] at alv; cases alv

set_option maxHeartbeats 8000000 in
/-- `extend(values)`'s triple, and under an oracle that `Grants` it throws only when the grown count passes
the maximum. -/
theorem extend_oracle (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_c : P.find copyFn.name = some copyFn)
    (found_e : P.find emptyFn_3.name = some emptyFn_3) (found_s : P.find sizeFn_3.name = some sizeFn_3)
    (found_dt : P.find dataFn_3.name = some dataFn_3)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (p : Value) (values : List Int) :
    TripleO P extendFn (ExtendPre pb off v l p values)
      (fun o m vs r m' => ExtendPost pb off v l values m vs r m' ∧
        (TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length) ≤ maxCount → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, ap, small, hval⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨nr, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨q0, rq0, adq0⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  have nlt : values.length < 2 ^ 61 := by simp only [ptrdiffMax] at small; omega
  have acc : extendFn.accepts [.ptr pb off 0, p, .int values.length] = true := by
    simp only [Func.accepts, extendFn]
    simp [ap]
    simp [MemTy.admits, IntTy.holds]
    omega
  have v0 : Val (m.allocLocals extendFn.locals [.ptr pb off 0, p, .int values.length]).1
      (F extendFn (List.range' m.next 23) 0 0) 0 m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals extendFn.locals [.ptr pb off 0, p, .int values.length]).1
      (F extendFn (List.range' m.next 23) 0 0) 1 (m.next + 1) .ptr p := enter_param rfl rfl ap
  have v2 : Val (m.allocLocals extendFn.locals [.ptr pb off 0, p, .int values.length]).1
      (F extendFn (List.range' m.next 23) 0 0) 2 (m.next + 2) u64 (.int values.length) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals extendFn.locals [.ptr pb off 0, p, .int values.length]).1
      (List.range' m.next 23) := Inv.enter fresh
  have nextE : (m.allocLocals extendFn.locals [.ptr pb off 0, p, .int values.length]).1.next = m.next + 23 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F extendFn (List.range' m.next 23) 0 0)) (fun r m' => ExtendPost pb off v l values m
    [.ptr pb off 0, p, .int values.length] r m' ∧ (TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length) ≤ maxCount → Granted orc r))
  generalize (m.allocLocals extendFn.locals [.ptr pb off 0, p, .int values.length]).1 = mE at v0 v1 v2 I0 nextE ⊢
  generalize hL0 : List.range' m.next 23 = L0 at v0 v1 v2 I0 ⊢
  have l0 : ∀ x, x < 23 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have len0 : L0.length = 23 := by rw [← hL0]; simp
  -- `live 3`, the span's object.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := extendFn) (b := 0) (i := 0) (x := 3) (n := 16)
    I0 rfl (l0 3 (by decide)) rfl
  generalize hL1 : L0.set 3 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 3 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l13 : L1[3]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self (by rw [len0]; decide)
  -- `live 4`, `&span` into it.
  obtain ⟨m2, R2, v4, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := extendFn) (b := 0) (i := 1) (x := 4) (ty := .ptr)
    (rv := .use (.addr 3)) (v := .ptr mE.next 0 0) I1 rfl (by rw [g1 4 (by decide)]; exact l0 4 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 4 m1.next)[3]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l13]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 4 m1.next = L2 at R2 v4 I2
  have g2 : ∀ y, y ≠ 4 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have own2 : m2.Own mE.next := Mem.Own.of_block_eq (e2 _ (by omega) (by omega)) own1
  -- `span.data = data`, `span.size = size`.
  have v12 : Val m2 (F extendFn L2 0 3) 1 (m.next + 1) .ptr p :=
    vmv v1 (by rw [g2 1 (by decide), g1 1 (by decide)]) (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have v22 : Val m2 (F extendFn L2 0 3) 2 (m.next + 2) u64 (.int values.length) :=
    vmv v2 (by rw [g2 2 (by decide), g1 2 (by decide)]) (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have size2 : (m2.blocks mE.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size1
  obtain ⟨m3, st3, hs3, rd3, own3, sz3, oth3⟩ := assign_at' (P := P) (o := orc) (k := k) (fn := extendFn) (L := L2) (b := 0)
    (i := 3) (off := 0) (ty := .ptr) (rv := .use (.copy (.var 1))) rfl v4 own2 (by rw [size2]; decide) v12.operand ap
  have I3 : Inv [] (fun _ => False) m m3 L2 :=
    I2.local_ (fun c lt => oth3 c (by omega)) (I2.fresh.store hs3) (alive_store hs3) (Nat.le_of_eq (store_next hs3).symm)
  have v23 : Val m3 (F extendFn L2 0 4) 2 (m.next + 2) u64 (.int values.length) := vmv v22 rfl (oth3 _ (by omega))
  have v43 : Val m3 (F extendFn L2 0 4) 4 m1.next .ptr (.ptr mE.next 0 0) := vmv v4 rfl (oth3 _ (by omega))
  obtain ⟨m4, st4, hs4, rd4, own4, sz4, oth4⟩ := assign_at' (P := P) (o := orc) (k := k) (fn := extendFn) (L := L2) (b := 0)
    (i := 4) (off := 8) (ty := u64) (rv := .use (.copy (.var 2))) rfl v43 own3 (by rw [sz3, size2]; decide) v23.operand
    (holds64 (by omega))
  have I4 : Inv [] (fun _ => False) m m4 L2 :=
    I3.local_ (fun c lt => oth4 c (by omega)) (I3.fresh.store hs4) (alive_store hs4) (Nat.le_of_eq (store_next hs4).symm)
  have n3 := store_next hs3
  have n4 := store_next hs4
  have SA4 : SpanAt m4 mE.next p values.length :=
    ⟨own4, by rw [read_store_disjoint hs4 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp [ptr_width])]; exact rd3, rd4⟩
  have v44 : Val m4 (F extendFn L2 0 5) 4 m1.next .ptr (.ptr mE.next 0 0) := vmv v43 rfl (oth4 _ (by omega))
  have v04 : Val m4 (F extendFn L2 0 5) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v0 (by rw [g2 0 (by decide), g1 0 (by decide)]) (by rw [oth4 _ (by omega), oth3 _ (by omega),
      e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have hn2 := I2.next
  -- `live 5`, `empty()` into it.
  obtain ⟨m4a, st4a, sl5, I4a, n4a, e4a⟩ := hlive (P := P) (o := orc) (k := k) (fn := extendFn) (H := []) (b := 0)
    (i := 5) (x := 5) (ty := bool) I4 rfl (by rw [g2 5 (by decide), g1 5 (by decide)]; exact l0 5 (by decide)) rfl
  generalize hL5 : L2.set 5 m4.next = L5 at st4a sl5 I4a
  have g5 : ∀ y, y ≠ 5 → L5[y]? = L2[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have v44a : Val m4a (F extendFn L5 0 6) 4 m1.next .ptr (.ptr mE.next 0 0) :=
    vmv v44 (g5 4 (by decide)) (e4a _ (by omega) (by omega))
  obtain ⟨m5', m5, k5, R5, I5, v5, K5, nx5', nx5, o5⟩ := hcall (P := P) (o := orc) (k := k) (fn := extendFn) (H := [])
    (b := 0) (i := 6) (x := 5) (ty := bool) (f := emptyFn_3) (U := .int (if values.length = 0 then 1 else 0))
    (vs := [.ptr mE.next 0 0]) I4a sl5 (by omega) (by omega) rfl
    (by simp only [Mem.operands, v44a.operand, Res.ok_bind, Res.pure_eq]) found_e
    (spanEmpty_correct P (.ptr mE.next 0 0) p values.length)
    ((SA4.of_eq (e4a _ (by omega) (by omega))).pre I4a.fresh) (fun r m' hp => emptyPost_val hp) (by split <;> rfl)
  have mv5 : ∀ {y c ty w}, Val m4a (F extendFn L5 0 6) y c ty w → c < m4a.next → c ≠ m4.next →
      Val m5 (F extendFn L5 0 7) y c ty w := fun hv lt ne =>
    vmv (vmvK (L' := L5) (b' := 0) (i' := 7) hv rfl K5 lt) rfl (o5 _ ne)
  have v05 := mv5 (vmv v04 (g5 0 (by decide)) (e4a _ (by omega) (by omega))) (by omega) (by omega)
  have v45 := mv5 v44a (by omega) (by omega)
  have SA5 : SpanAt m5 mE.next p values.length :=
    ((SA4.of_eq (e4a _ (by omega) (by omega))).of_all K5 (by omega)).of_eq (o5 _ (by omega))
  have R5' : Reach P orc (St mE k (F extendFn L0 0 0)) (St m5 k5 (F extendFn L5 0 7)) :=
    ((((Reach.one st1).trans R2).step st3).step st4).step st4a |>.trans R5
  by_cases e0 : values = []
  · -- No value: `return`.
    subst e0
    have stB : P.step orc (St m5 k5 (F extendFn L5 0 7)) = St m5 k5 (F extendFn L5 1 0) := by
      rw [step_branch' rfl v5.int]; rfl
    have stE : P.step orc (St m5 k5 (F extendFn L5 1 0)) =
        { mem := m5.release (F extendFn L5 1 0), made := k5, stack := [], status := .ret none } := step_ret_none' rfl
    obtain ⟨kF, freshF, deadF, nextF⟩ := I5.release (fr := F extendFn L5 1 0) rfl
    have rdF : ∀ o ty, (m5.release (F extendFn L5 1 0)).read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty :=
      fun o ty => kF.read pb o 0 ty plt id (by simp)
    refine ((R5'.step stB).step stE).done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨v, by simp [TbcDs.Vec.extend],
      by simpa using h.of_keepsAll kF.all fresh, rdF off .ptr, kF.weaken (by simp) (by simp),
      fun _ => Loads.of_all kF.all freshF nextF deadF, Or.inl ⟨by simp; omega, fun hb => by unfold Owns; rw [rdF], deadF⟩,
      freshF, nextF⟩, fun _ _ _ e => by cases e⟩
  have npos : 0 < values.length := List.length_pos_iff.2 e0
  have stB : P.step orc (St m5 k5 (F extendFn L5 0 7)) = St m5 k5 (F extendFn L5 2 0) := by
    rw [step_branch' rfl v5.int]; simp [show values.length ≠ 0 by omega]
  have hn5 := I5.next
  have lk5 : ∀ y, 6 ≤ y → y < 23 → L5[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g5 y (by omega), g2 y (by omega), g1 y (by omega)]; exact l0 y h2
  have rdI : ∀ (mm : Mem) (LL : List Nat), Inv [] (fun _ => False) m mm LL → ∀ o ty,
      mm.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty := fun mm LL I o ty => I.keeps.read pb o 0 ty plt id (by simp)
  have canI : ∀ (mm : Mem) (LL : List Nat), Inv [] (fun _ => False) m mm LL → mm.CanRead (.ptr pb off 0) :=
    fun mm LL I => (I.keeps.root pb nr plt id root).canRead off
  -- `live 6`, `live 7`, `size_` into the latter.
  obtain ⟨m6, st6, sl6, I6, n6, e6⟩ := hlive (P := P) (o := orc) (k := k5) (fn := extendFn) (H := []) (b := 2)
    (i := 0) (x := 6) (ty := u64) I5 rfl (lk5 6 (by decide) (by decide)) rfl
  generalize hL6 : L5.set 6 m5.next = L6 at st6 sl6 I6
  have g6 : ∀ y, y ≠ 6 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m7a, st7a, sl7, I7a, n7a, e7a⟩ := hlive (P := P) (o := orc) (k := k5) (fn := extendFn) (H := []) (b := 2)
    (i := 1) (x := 7) (ty := u64) I6 rfl (by rw [g6 7 (by decide)]; exact lk5 7 (by decide) (by decide)) rfl
  generalize hL7 : L6.set 7 m6.next = L7 at st7a sl7 I7a
  have g7 : ∀ y, y ≠ 7 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have v07a : Val m7a (F extendFn L7 2 2) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v05 (by rw [g7 0 (by decide), g6 0 (by decide)]) (by rw [e7a _ (by omega) (by omega), e6 _ (by omega) (by omega)])
  obtain ⟨m7b, op7, hl7, -, nx7b, -, -⟩ := operand_field (k := 16) v07a.loc v07a.own v07a.read (canI _ _ I7a)
    (by rw [rdI _ _ I7a]; exact h.size)
  obtain ⟨m7, st7, I7, v7, n7, o7⟩ := hassign (P := P) (o := orc) (k := k5) (fn := extendFn) (H := []) (b := 2) (i := 2)
    (x := 7) (ty := u64) (m := m7a) (I7a.load hl7) (sl7.of_load hl7) (by omega) rfl (rvalue_use op7) (holds64 (by omega))
  have mv7 : ∀ {y c ty w bb ii}, Val m5 (F extendFn L5 bb ii) y c ty w → y ≠ 6 → y ≠ 7 → c < m5.next → c ≠ m.next + 6 →
      c ≠ m.next + 7 → Val m7 (F extendFn L7 2 3) y c ty w :=
    fun hv n6' n7' lt c6 c7 => vmv ((vmv (b' := 2) (i' := 2) hv (by rw [g7 _ n7', g6 _ n6']) (by rw [e7a _ (by omega) (by omega),
      e6 _ (by omega) (by omega)])).of_load hl7) rfl (o7 _ (by omega))
  -- `live 8`, `values.size()` into it.
  obtain ⟨m8a, st8a, sl8, I8a, n8a, e8a⟩ := hlive (P := P) (o := orc) (k := k5) (fn := extendFn) (H := []) (b := 2)
    (i := 3) (x := 8) (ty := u64) I7 rfl (by rw [g7 8 (by decide), g6 8 (by decide)]; exact lk5 8 (by decide) (by decide))
    rfl
  generalize hL8 : L7.set 8 m7.next = L8 at st8a sl8 I8a
  have g8 : ∀ y, y ≠ 8 → L8[y]? = L7[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
  have v48a : Val m8a (F extendFn L8 2 4) 4 m1.next .ptr (.ptr mE.next 0 0) :=
    vmv (mv7 v45 (by decide) (by decide) (by omega) (by omega) (by omega)) (g8 4 (by decide)) (e8a _ (by omega) (by omega))
  have SA7 : SpanAt m7 mE.next p values.length :=
    ((SA5.of_eq (by rw [e7a _ (by omega) (by omega), e6 _ (by omega) (by omega)])).of_eq
      (Mem.Own.load_eq (SA5.of_eq (by rw [e7a _ (by omega) (by omega), e6 _ (by omega) (by omega)])).own hl7)).of_eq
      (o7 _ (by omega))
  obtain ⟨m8', m8, k8, R8, I8, v8, K8, nx8', nx8, o8⟩ := hcall (P := P) (o := orc) (k := k5) (fn := extendFn) (H := [])
    (b := 2) (i := 4) (x := 8) (ty := u64) (f := sizeFn_3) (U := .int values.length)
    (vs := [.ptr mE.next 0 0]) I8a sl8 (by omega) (by omega) rfl
    (by simp only [Mem.operands, v48a.operand, Res.ok_bind, Res.pure_eq]) found_s
    (spanSize_correct P (.ptr mE.next 0 0) p values.length)
    ((SA7.of_eq (e8a _ (by omega) (by omega))).pre I8a.fresh) (fun r m' hp => sizePost_val hp) (holds64 (by omega))
  have mv8 : ∀ {y c ty w}, Val m7 (F extendFn L7 2 3) y c ty w → y ≠ 8 → c < m7.next → c ≠ m.next + 8 →
      Val m8 (F extendFn L8 2 5) y c ty w :=
    fun hv ne lt c8 => vmv (vmvK (L' := L8) (b' := 2) (i' := 5) (vmv (b' := 2) (i' := 4) hv rfl (e8a _ (by omega) (by omega))) (g8 _ ne) K8
      (by omega)) rfl (o8 _ (by omega))
  have lk8 : ∀ y, 9 ≤ y → y < 23 → L8[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g8 y (by omega), g7 y (by omega), g6 y (by omega)]; exact lk5 y (by omega) h2
  -- `live 9`, `size_ + values.size()` into it, then into `count`.
  have v78 : Val m8 (F extendFn L8 2 5) 7 m6.next u64 (.int v.size) := mv8 v7 (by decide) (by omega) (by omega)
  obtain ⟨m9a, st9a, sl9, I9a, n9a, e9a⟩ := hlive (P := P) (o := orc) (k := k8) (fn := extendFn) (H := []) (b := 2)
    (i := 5) (x := 9) (ty := u64) I8 rfl (lk8 9 (by decide) (by decide)) rfl
  generalize hL9 : L8.set 9 m8.next = L9 at st9a sl9 I9a
  have g9 : ∀ y, y ≠ 9 → L9[y]? = L8[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have v79 : Val m9a (F extendFn L9 2 6) 7 m6.next u64 (.int v.size) :=
    vmv v78 (g9 7 (by decide)) (e9a _ (by omega) (by omega))
  have v89 : Val m9a (F extendFn L9 2 6) 8 m7.next u64 (.int values.length) :=
    vmv v8 (g9 8 (by decide)) (e9a _ (by omega) (by omega))
  obtain ⟨m9, st9, I9, v9, n9, o9⟩ := hassign (P := P) (o := orc) (k := k8) (fn := extendFn) (H := []) (b := 2) (i := 6)
    (x := 9) (ty := u64) (m := m9a) I9a sl9 (by omega) rfl
    (rvalue_binop' v79.int v89.int (add_eval (by omega) (by omega) (by omega))) (holds64 (by omega))
  have sl69 : Slot m9 (F extendFn L9 2 7) 6 m5.next u64 := by
    have a := smv (L' := L7) (b' := 2) (i' := 2) sl6 (g7 6 (by decide)) (e7a _ (by omega) (by omega))
    have b := smv (L' := L7) (b' := 2) (i' := 3) (a.of_load hl7) rfl (o7 _ (by omega))
    have c := smv (L' := L8) (b' := 2) (i' := 4) b (g8 6 (by decide)) (e8a _ (by omega) (by omega))
    have d := smv (L' := L8) (b' := 2) (i' := 5) (smvK (b' := 2) (i' := 4) c K8 (by omega)) rfl (o8 _ (by omega))
    have e := smv (L' := L9) (b' := 2) (i' := 6) d (g9 6 (by decide)) (e9a _ (by omega) (by omega))
    exact smv (L' := L9) (b' := 2) (i' := 7) e rfl (o9 _ (by omega))
  obtain ⟨m9c, st9c, I9c, v6, n9c, o9c⟩ := hassign (P := P) (o := orc) (k := k8) (fn := extendFn) (H := []) (b := 2) (i := 7)
    (x := 6) (ty := u64) (m := m9) I9 sl69 (by omega) rfl (rvalue_use v9.next.operand) (holds64 (by omega))
  -- `live 10`, `capacity_ < count` into it.
  obtain ⟨m10a, st10a, sl10, I10a, n10a, e10a⟩ := hlive (P := P) (o := orc) (k := k8) (fn := extendFn) (H := []) (b := 2)
    (i := 8) (x := 10) (ty := bool) I9c rfl (by rw [g9 10 (by decide)]; exact lk8 10 (by decide) (by decide)) rfl
  generalize hL10 : L9.set 10 m9c.next = L10 at st10a sl10 I10a
  have g10 : ∀ y, y ≠ 10 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have mv10 : ∀ {y c ty w bb ii}, Val m8 (F extendFn L8 bb ii) y c ty w → y ≠ 6 → y ≠ 9 → y ≠ 10 → c < m8.next →
      c ≠ m.next + 9 → c ≠ m.next + 10 → c ≠ m5.next → Val m10a (F extendFn L10 2 9) y c ty w :=
    fun hv n6' n9' n10' lt c9 c10 c6 => vmv (b' := 2) (i' := 9) hv (by rw [g10 _ n10', g9 _ n9'])
      (by rw [e10a _ (by omega) (by omega), o9c _ (by omega), o9 _ (by omega), e9a _ (by omega) (by omega)])
  have v010 := mv10 (mv8 (mv7 v05 (by decide) (by decide) (by omega) (by omega) (by omega)) (by decide) (by omega)
    (by omega)) (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
  have v410 := mv10 (mv8 (mv7 v45 (by decide) (by decide) (by omega) (by omega) (by omega)) (by decide) (by omega)
    (by omega)) (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
  have v610 : Val m10a (F extendFn L10 2 9) 6 m5.next u64 (.int ((v.size + values.length : Nat) : Int)) :=
    vmv v6 (g10 6 (by decide)) (e10a _ (by omega) (by omega))
  obtain ⟨m10b, op10, hl10, -, nx10b, -, -⟩ := operand_field (k := 24) v010.loc v010.own v010.read (canI _ _ I10a)
    (by rw [rdI _ _ I10a]; exact h.cap)
  obtain ⟨m10, st10, I10, v10, n10, o10⟩ := hassign (P := P) (o := orc) (k := k8) (fn := extendFn) (H := []) (b := 2)
    (i := 9) (x := 10) (ty := bool) (m := m10a) (I10a.load hl10) (sl10.of_load hl10) (by omega) rfl
    (rvalue_binop' (int_of_operand op10) (v610.of_load hl10).int (lt_eval (by omega) (by omega))) (by split <;> rfl)
  have SA10 : SpanAt m10 mE.next p values.length := by
    have a := (SA7.of_eq (e8a _ (by omega) (by omega))).of_all K8 (by omega)
    have b := ((a.of_eq (o8 _ (by omega))).of_eq (e9a _ (by omega) (by omega))).of_eq (o9 _ (by omega))
    have c := (b.of_eq (o9c _ (by omega))).of_eq (e10a _ (by omega) (by omega))
    exact (c.of_eq (Mem.Own.load_eq c.own hl10)).of_eq (o10 _ (by omega))
  have mvB : ∀ {y c ty w}, Val m10a (F extendFn L10 2 9) y c ty w → c ≠ m9c.next → Val m10 (F extendFn L10 2 10) y c ty w :=
    fun hv ne => vmv (hv.of_load hl10) rfl (o10 _ ne)
  have R10 : Reach P orc (St mE k (F extendFn L0 0 0)) (St m10 k8 (F extendFn L10 2 10)) :=
    (((((((((R5'.step stB).step st6).step st7a).step st7).step st8a).trans R8).step st9a).step st9).step st9c).step
      st10a |>.step st10
  have lk10 : ∀ y, 11 ≤ y → y < 23 → L10[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g10 y (by omega), g9 y (by omega)]; exact lk8 y (by omega) h2
  have v0B := (mvB v010 (by omega)).retarget (fr' := F extendFn L10 4 0) rfl rfl
  have v4B := (mvB v410 (by omega)).retarget (fr' := F extendFn L10 4 0) rfl rfl
  have v6B : Val m10 (F extendFn L10 4 0) 6 m5.next u64 (.int ((v.size + values.length : Nat) : Int)) :=
    (mvB v610 (by omega)).retarget rfl rfl
  have hn10 : m9c.next < m10.next := by omega
  obtain ⟨⟨sb, so, st, hp, cs, rv⟩, nov⟩ := hval e0
  subst hp
  by_cases room : v.size + values.length ≤ v.raw.cap
  · have stB2 : P.step orc (St m10 k8 (F extendFn L10 2 10)) = St m10 k8 (F extendFn L10 4 0) := by
      rw [step_branch' rfl v10.int]; simp [show ¬(v.raw.cap < v.size + values.length) by omega]
    exact (R10.step stB2).fin (ext_room P nm found_c found_s found_dt fresh h small npos cs rv
      (fun hb ow e => nov sb so st hb rfl ow e room) room I10 v0B v4B v6B SA10 (lk10 20 (by decide) (by decide))
      (lk10 21 (by decide) (by decide)) (lk10 22 (by decide) (by decide)) (by omega) (by omega) (by omega) (by omega)
      (by omega) (by omega))
  · have stB2 : P.step orc (St m10 k8 (F extendFn L10 2 10)) = St m10 k8 (F extendFn L10 3 0) := by
      rw [step_branch' rfl v10.int]; simp [show v.raw.cap < v.size + values.length by omega]
    exact (R10.step stB2).fin (ext_grow P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_g found_c
      found_s found_dt fresh h small npos cs rv (by omega) I10 (v0B.retarget rfl rfl) (v4B.retarget rfl rfl)
      (v6B.retarget rfl rfl) SA10 (fun y h1 h2 => lk10 y h1 (by omega)) (by omega) (by omega) (by omega) (by omega)
      (by omega) (by omega))

theorem extend_correct (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_c : P.find copyFn.name = some copyFn)
    (found_e : P.find emptyFn_3.name = some emptyFn_3) (found_s : P.find sizeFn_3.name = some sizeFn_3)
    (found_dt : P.find dataFn_3.name = some dataFn_3)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (p : Value) (values : List Int) :
    Triple P extendFn (ExtendPre pb off v l p values) (ExtendPost pb off v l values) :=
  (extend_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_g found_c found_e found_s found_dt
    pb off v l p values).triple fun _ _ _ _ _ h => h.1

/-! ## `Vec(memory, values)` -/

/-- A frame that allocated `hb`, the only block alive from `m1.next` on after a call that kept the rest as
`k` says: it keeps `hb` alive with its locals. -/
theorem Inv.grown {rs : List (Value × Nat)} {own : Nat → Prop} {m m1 m2 : Mem} {l : List Nat} {hb : Nat}
    (I : Inv rs own m m1 l) (k : KeepsOut m1.next m1 m2 rs own) (fresh : m2.Fresh)
    (only : ∀ b, m1.next ≤ b → (m2.blocks b).alive = true → b = hb) (le : m1.next ≤ hb) (lt : hb < m2.next) :
    Inv rs own m m2 (hb :: l) := by
  refine ⟨fresh, fun b le' alv => ?_, I.keeps.trans (k.mono I.next), by have := I.next; omega, fun b hb' => ?_,
    fun b hb' => ?_⟩
  · by_cases lt' : b < m1.next
    · cases hm : (m1.blocks b).alive with
      | true => exact List.mem_cons_of_mem _ (I.conf b le' hm)
      | false => rw [k.dead b lt' hm] at alv; cases alv
    · rw [only b (by omega) alv]; exact List.mem_cons_self
  · rcases List.mem_cons.1 hb' with rfl | hl
    · have := I.next; omega
    · exact I.above b hl
  · rcases List.mem_cons.1 hb' with rfl | hl
    · exact lt
    · have := I.below b hl; omega

/-- A call's `KeepsOut` whose blocks owned all lie from `N` on keeps every block below as any other does. -/
theorem KeepsOut.clean {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own own' : Nat → Prop}
    (k : KeepsOut N m m' rs own) (no : ∀ b, b < N → ¬own b) : KeepsOut N m m' rs own' :=
  ⟨fun b off t ty lt _ out => k.read b off t ty lt (no b lt) out, fun b off t lt _ ap c => k.can b off t lt (no b lt) ap c,
    fun b k' lt _ r => k.root b k' lt (no b lt) r, fun b lt _ o => k.owned b lt (no b lt) o, k.dead, k.kind⟩

/-- What `Vec(memory, values)` needs: a fresh memory; `this`, 32 bytes its block's root may write; the
allocator, a pointer; the span's data, a pointer, and its size, the number of `values`, whose bytes are at
most `PTRDIFF_MAX`; and, when there is a value, the `int`s at the data reading `values`, apart from the 32
bytes the constructor writes first, and through the root when in their block, whose root's writes would
otherwise disable the tag (the model's permissions are per block). -/
def CtorPre (pb off : Nat) (a p : Value) (values : List Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, a, p, .int values.length] ∧ (∃ nr, m.Root pb nr ∧ off + 32 ≤ nr) ∧
    MemTy.ptr.admits a = true ∧ MemTy.ptr.admits p = true ∧ 4 * values.length ≤ ptrdiffMax ∧
    (values ≠ [] → IntsAt m p values ∧ ∀ sb so st, p = .ptr sb so st → sb = pb →
      st = 0 ∧ (so + 4 * values.length ≤ off ∨ off + 32 ≤ so))

/-- On a return, the `Vec` holds exactly the values, in storage of their number, as the model's `reserve` of
an empty `Vec` then `extend` give, its allocator the one given; nothing below the call changed but its 32
bytes; its storage, if any, a block from `m.next` on, the only one alive from there. On an exception,
`std::bad_alloc` of `malloc`'s null for storage of the values, with nothing allocated; the constructor's
object is not built then, so the theorem says nothing of its 32 bytes. It never traps. -/
def CtorPost (pb off : Nat) (a : Value) (values : List Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ v1 v', emptyVec.reserve values.length = .ok v1 ∧ v1.extend 16 values = .ok v' ∧
      VecAt m' pb off v' values ∧ v'.raw.cap = values.length ∧ m'.read (.ptr pb off 0) .ptr = some a ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (fun _ => False) ∧ (∀ hb, Owns m' pb off hb → m.next ≤ hb) ∧
      (∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b) ∧ m'.Fresh ∧ m.next ≤ m'.next
  | .unwind e, m' => values ≠ [] ∧ e = "std::bad_alloc" ∧ KeepsOut m.next m m' [(.ptr pb off 0, 32)] (fun _ => False) ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

set_option maxHeartbeats 16000000 in
/-- `Vec(memory, values)`'s triple, and under an oracle that `Grants` it does not throw. -/
theorem ctor_oracle (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_c : P.find copyFn.name = some copyFn)
    (found_e : P.find emptyFn_3.name = some emptyFn_3) (found_s : P.find sizeFn_3.name = some sizeFn_3)
    (found_dt : P.find dataFn_3.name = some dataFn_3) (found_rl : P.find reallocateFn.name = some reallocateFn)
    (found_rs : P.find reserveFn.name = some reserveFn) (found_x : P.find extendFn.name = some extendFn)
    (pb off : Nat) (a p : Value) (values : List Int) :
    TripleO P VecFn_2 (CtorPre pb off a p values) (fun o m vs r m' => CtorPost pb off a values m vs r m' ∧ Granted o r) := by
  intro orc m vs k ⟨fresh, hvs, ⟨nr, root, fits⟩, aa, ap, small, hval⟩
  subst hvs
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have nlt : values.length < 2 ^ 61 := by simp only [ptrdiffMax] at small; omega
  have acc : VecFn_2.accepts [.ptr pb off 0, a, p, .int values.length] = true := by
    simp only [Func.accepts, VecFn_2]
    simp [aa, ap]
    simp [MemTy.admits, IntTy.holds]
    omega
  have v0 : Val (m.allocLocals VecFn_2.locals [.ptr pb off 0, a, p, .int values.length]).1
      (F VecFn_2 (List.range' m.next 9) 0 0) 0 m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals VecFn_2.locals [.ptr pb off 0, a, p, .int values.length]).1
      (F VecFn_2 (List.range' m.next 9) 0 0) 1 (m.next + 1) .ptr a := enter_param rfl rfl aa
  have v2 : Val (m.allocLocals VecFn_2.locals [.ptr pb off 0, a, p, .int values.length]).1
      (F VecFn_2 (List.range' m.next 9) 0 0) 2 (m.next + 2) .ptr p := enter_param rfl rfl ap
  have v3 : Val (m.allocLocals VecFn_2.locals [.ptr pb off 0, a, p, .int values.length]).1
      (F VecFn_2 (List.range' m.next 9) 0 0) 3 (m.next + 3) u64 (.int values.length) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals VecFn_2.locals [.ptr pb off 0, a, p, .int values.length]).1
      (List.range' m.next 9) := Inv.enter fresh
  have nextE : (m.allocLocals VecFn_2.locals [.ptr pb off 0, a, p, .int values.length]).1.next = m.next + 9 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F VecFn_2 (List.range' m.next 9) 0 0)) (fun r m' => CtorPost pb off a values m
    [.ptr pb off 0, a, p, .int values.length] r m' ∧ Granted orc r)
  generalize (m.allocLocals VecFn_2.locals [.ptr pb off 0, a, p, .int values.length]).1 = mE at v0 v1 v2 v3 I0 nextE ⊢
  generalize hL0 : List.range' m.next 9 = L0 at v0 v1 v2 v3 I0 ⊢
  have l0 : ∀ x, x < 9 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have len0 : L0.length = 9 := by rw [← hL0]; simp
  -- `live 4`, the span's object; `live 5`, `&span` into it.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := VecFn_2) (b := 0) (i := 0)
    (x := 4) (n := 16) I0 rfl (l0 4 (by decide)) rfl
  generalize hL1 : L0.set 4 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 4 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l14 : L1[4]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self (by rw [len0]; decide)
  obtain ⟨m2, R2, v5, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := VecFn_2) (b := 0) (i := 1) (x := 5)
    (ty := .ptr) (rv := .use (.addr 4)) (v := .ptr mE.next 0 0) I1 rfl (by rw [g1 5 (by decide)]; exact l0 5 (by decide))
    rfl rfl
    (fun m' _ => by
      have : (L1.set 5 m1.next)[4]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l14]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 5 m1.next = L2 at R2 v5 I2
  have g2 : ∀ y, y ≠ 5 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have own2 : m2.Own mE.next := Mem.Own.of_block_eq (e2 _ (by omega) (by omega)) own1
  have size2 : (m2.blocks mE.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size1
  have mv2 : ∀ {y c ty w}, Val mE (F VecFn_2 L0 0 0) y c ty w → y ≠ 4 → y ≠ 5 → c < m.next + 4 →
      Val m2 (F VecFn_2 L2 0 3) y c ty w := fun hv n4 n5 lt =>
    vmv hv (by rw [g2 _ n5, g1 _ n4]) (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  -- `span.data = data`, `span.size = size`.
  obtain ⟨m3, st3, hs3, rd3, own3, sz3, oth3⟩ := assign_at' (P := P) (o := orc) (k := k) (fn := VecFn_2) (L := L2) (b := 0)
    (i := 3) (off := 0) (ty := .ptr) (rv := .use (.copy (.var 2))) rfl v5 own2 (by rw [size2]; decide)
    (mv2 v2 (by decide) (by decide) (by omega)).operand ap
  have I3 : Inv [] (fun _ => False) m m3 L2 :=
    I2.local_ (fun c lt => oth3 c (by omega)) (I2.fresh.store hs3) (alive_store hs3) (Nat.le_of_eq (store_next hs3).symm)
  obtain ⟨m4, st4, hs4, rd4, own4, sz4, oth4⟩ := assign_at' (P := P) (o := orc) (k := k) (fn := VecFn_2) (L := L2) (b := 0)
    (i := 4) (off := 8) (ty := u64) (rv := .use (.copy (.var 3))) rfl (vmv v5 rfl (oth3 _ (by omega))) own3
    (by rw [sz3, size2]; decide) (vmv (mv2 v3 (by decide) (by decide) (by omega)) rfl (oth3 _ (by omega))).operand
    (holds64 (by omega))
  have I4 : Inv [] (fun _ => False) m m4 L2 :=
    I3.local_ (fun c lt => oth4 c (by omega)) (I3.fresh.store hs4) (alive_store hs4) (Nat.le_of_eq (store_next hs4).symm)
  have n3 := store_next hs3
  have n4 := store_next hs4
  have SA4 : SpanAt m4 mE.next p values.length :=
    ⟨own4, by rw [read_store_disjoint hs4 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp [ptr_width])]; exact rd3, rd4⟩
  have mv4 : ∀ {y c ty w}, Val m2 (F VecFn_2 L2 0 3) y c ty w → c ≠ mE.next → Val m4 (F VecFn_2 L2 0 5) y c ty w :=
    fun hv ne => vmv hv rfl (by rw [oth4 _ ne, oth3 _ ne])
  have v04 := mv4 (mv2 v0 (by decide) (by decide) (by omega)) (by omega)
  have v14 := mv4 (mv2 v1 (by decide) (by decide) (by omega)) (by omega)
  have v54 : Val m4 (F VecFn_2 L2 0 5) 5 m1.next .ptr (.ptr mE.next 0 0) := mv4 v5 (by omega)
  have pin : ∀ (j : Nat) (ty : MemTy), j + ty.width ≤ 32 → ∀ pb' poff pt qb qoff qt, Value.ptr pb off 0 = .ptr pb' poff pt →
      Value.ptr pb (off + j) 0 = .ptr qb qoff qt → pb' = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 32 :=
    fun j ty hj _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by omega⟩
  -- `memory_ = &memory`, `items_ = nullptr`.
  obtain ⟨m5, hw5, hs5, rd5, root5, n5, o5⟩ := field_store (k := 0) (ty := .ptr) (v := a) v04
    (I4.keeps.root pb nr plt id root) (by simp [ptr_width]; omega) aa
  have st5 : P.step orc (St m4 k (F VecFn_2 L2 0 5)) = St m5 k (F VecFn_2 L2 0 6) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v14.operand) hw5)
  have I5 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m m5 L2 :=
    (I4.weaken (by simp) (by simp)).store (p := .ptr pb off 0) (n := 32) hs5 (by simp) (pin 0 .ptr (by simp [ptr_width]))
      ⟨_, _, _, rfl⟩
  have mv5 : ∀ {y c ty w}, Val m4 (F VecFn_2 L2 0 5) y c ty w → c ≠ pb → Val m5 (F VecFn_2 L2 0 6) y c ty w :=
    fun hv ne => vmv hv rfl (o5 _ ne)
  obtain ⟨m6, hw6, hs6, rd6, root6, n6, o6⟩ := field_store (k := 8) (ty := .ptr) (v := .null) (mv5 v04 (by omega)) root5
    (by simp [ptr_width]; omega) rfl
  have st6 : P.step orc (St m5 k (F VecFn_2 L2 0 6)) = St m6 k (F VecFn_2 L2 0 7) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use operand_null) hw6)
  have I6 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m m6 L2 :=
    I5.store (p := .ptr pb off 0) (n := 32) hs6 (by simp) (pin 8 .ptr (by simp [ptr_width])) ⟨_, _, _, rfl⟩
  have mv6 : ∀ {y c ty w}, Val m4 (F VecFn_2 L2 0 5) y c ty w → c ≠ pb → Val m6 (F VecFn_2 L2 0 7) y c ty w :=
    fun hv ne => vmv hv rfl (by rw [o6 _ ne, o5 _ ne])
  -- `live 6`, `0` into it, `size_ = 0`.
  obtain ⟨m7, R7, v6, I7, n7, e7⟩ := live_assign (P := P) (o := orc) (k := k) (fn := VecFn_2) (b := 0) (i := 7) (x := 6)
    (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I6 rfl
    (by rw [g2 6 (by decide), g1 6 (by decide)]; exact l0 6 (by decide)) rfl rfl
    (fun m' _ => rvalue_cast_eq (int_const 0) zero_wrap) rfl
  generalize hL7 : L2.set 6 m6.next = L7 at R7 v6 I7
  have g7 : ∀ y, y ≠ 6 → L7[y]? = L2[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have v07 : Val m7 (F VecFn_2 L7 0 9) 0 m.next .ptr (.ptr pb off 0) :=
    vmv (mv6 v04 (by omega)) (g7 0 (by decide)) (e7 _ (by omega) (by omega))
  have root6' : m7.Root pb nr := Mem.Root.of_block_eq (e7 _ (by omega) (by omega)) root6
  obtain ⟨m8, hw8, hs8, rd8, root8, n8, o8⟩ := field_store (k := 16) (ty := u64) (v := .int 0) v07 root6'
    (by simp [u64_width]; omega) rfl
  have st8 : P.step orc (St m7 k (F VecFn_2 L7 0 9)) = St m8 k (F VecFn_2 L7 0 10) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v6.operand) hw8)
  have I8 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m m8 L7 :=
    I7.store (p := .ptr pb off 0) (n := 32) hs8 (by simp) (pin 16 u64 (by simp [u64_width])) ⟨_, _, _, rfl⟩
  -- `live 7`, `0` into it, `capacity_ = 0`.
  obtain ⟨m9, R9, v7, I9, n9, e9⟩ := live_assign (P := P) (o := orc) (k := k) (fn := VecFn_2) (b := 0) (i := 10) (x := 7)
    (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I8 rfl
    (by rw [g7 7 (by decide), g2 7 (by decide), g1 7 (by decide)]; exact l0 7 (by decide)) rfl rfl
    (fun m' _ => rvalue_cast_eq (int_const 0) zero_wrap) rfl
  generalize hL9 : L7.set 7 m8.next = L9 at R9 v7 I9
  have g9 : ∀ y, y ≠ 7 → L9[y]? = L7[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have v09 : Val m9 (F VecFn_2 L9 0 12) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v07 (g9 0 (by decide)) (by rw [e9 _ (by omega) (by omega), o8 _ (by omega)])
  have root9 : m9.Root pb nr := Mem.Root.of_block_eq (e9 _ (by omega) (by omega)) root8
  obtain ⟨m10, hw10, hs10, rd10, root10, n10, o10⟩ := field_store (k := 24) (ty := u64) (v := .int 0) v09 root9
    (by simp [u64_width]; omega) rfl
  have st10 : P.step orc (St m9 k (F VecFn_2 L9 0 12)) = St m10 k (F VecFn_2 L9 0 13) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v7.operand) hw10)
  have I10 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m m10 L9 :=
    I9.store (p := .ptr pb off 0) (n := 32) hs10 (by simp) (pin 24 u64 (by simp [u64_width])) ⟨_, _, _, rfl⟩
  have hn10 := I10.next
  have nE : mE.next ≠ pb := by omega
  have SA10 : SpanAt m10 mE.next p values.length := by
    have a1 := (SA4.of_eq (o5 _ nE)).of_eq (o6 _ nE)
    have a2 := (a1.of_eq (e7 _ (by omega) (by omega))).of_eq (o8 _ nE)
    exact (a2.of_eq (e9 _ (by omega) (by omega))).of_eq (o10 _ nE)
  have mv10 : ∀ {y c ty w}, Val m4 (F VecFn_2 L2 0 5) y c ty w → y ≠ 6 → y ≠ 7 → c ≠ pb → c < m4.next →
      c ≠ m.next + 6 → c ≠ m.next + 7 → Val m10 (F VecFn_2 L9 0 13) y c ty w := fun hv n6' n7' ne lt c6 c7 =>
    vmv (mv6 hv ne) (by rw [g9 _ n7', g7 _ n6']) (by rw [o10 _ ne, e9 _ c7 (by omega), o8 _ ne, e7 _ c6 (by omega)])
  -- The `Vec` as it is now: empty, with no storage.
  have rd10' : ∀ (j : Nat) (ty : MemTy), j + ty.width ≤ 16 →
      m10.read (.ptr pb (off + j) 0) ty = m6.read (.ptr pb (off + j) 0) ty := by
    intro j ty h1
    rw [read_store_disjoint hs10 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega),
      read_of_block_eq (e9 _ (by omega) (by omega)),
      read_store_disjoint hs8 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega),
      read_of_block_eq (e7 _ (by omega) (by omega))]
  have VE : VecAt m10 pb off emptyVec [] := by
    refine ⟨⟨rfl, by simp [emptyVec, TbcDs.Raw.fresh], fun i => rfl⟩, ⟨nr, root10, fits⟩, ⟨a, ?_, aa⟩,
      ⟨.null, ?_, Or.inl ⟨rfl, rfl⟩⟩, ?_, rd10, by simp [emptyVec, TbcDs.Raw.fresh]⟩
    · rw [show off = off + 0 by rfl, rd10' 0 .ptr (by simp [ptr_width]),
        read_store_disjoint hs6 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [ptr_width]; omega)]
      exact rd5
    · rw [rd10' 8 .ptr (by simp [ptr_width])]; exact rd6
    · rw [read_store_disjoint hs10 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega),
        read_of_block_eq (e9 _ (by omega) (by omega))]
      exact rd8
  -- `live 8`, `values.size()` into it.
  have l98 : L9[8]? = some (m.next + 8) := by
    rw [g9 8 (by decide), g7 8 (by decide), g2 8 (by decide), g1 8 (by decide)]; exact l0 8 (by decide)
  obtain ⟨m11a, st11a, sl8, I11a, n11a, e11a⟩ := hlive (P := P) (o := orc) (k := k) (fn := VecFn_2) (H := []) (b := 0)
    (i := 13) (x := 8) (ty := u64) I10 rfl l98 rfl
  generalize hL11 : L9.set 8 m10.next = L11 at st11a sl8 I11a
  have g11 : ∀ y, y ≠ 8 → L11[y]? = L9[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  have v511a : Val m11a (F VecFn_2 L11 0 14) 5 m1.next .ptr (.ptr mE.next 0 0) :=
    vmv (mv10 v54 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)) (g11 5 (by decide))
      (e11a _ (by omega) (by omega))
  obtain ⟨m11', m11, k11, R11, I11, v8, K11, nx11', nx11, o11⟩ := hcall (P := P) (o := orc) (k := k) (fn := VecFn_2)
    (H := []) (b := 0) (i := 14) (x := 8) (ty := u64) (f := sizeFn_3) (U := .int values.length)
    (vs := [.ptr mE.next 0 0]) I11a sl8 (by omega) (by omega) rfl
    (by simp only [Mem.operands, v511a.operand, Res.ok_bind, Res.pure_eq]) found_s
    (spanSize_correct P (.ptr mE.next 0 0) p values.length)
    ((SA10.of_eq (e11a _ (by omega) (by omega))).pre I11a.fresh) (fun r m' hp => sizePost_val hp) (holds64 (by omega))
  have mv11 : ∀ {y c ty w}, Val m10 (F VecFn_2 L9 0 13) y c ty w → y ≠ 8 → c < m10.next → c ≠ m.next + 8 →
      Val m11 (F VecFn_2 L11 0 15) y c ty w := fun hv ne lt c8 =>
    vmv (vmvK (b' := 0) (i' := 14) (vmv (b' := 0) (i' := 14) hv (g11 _ ne) (e11a _ c8 (by omega))) rfl K11 (by omega))
      rfl (o11 _ (by omega))
  have SA11 : SpanAt m11 mE.next p values.length :=
    ((SA10.of_eq (e11a _ (by omega) (by omega))).of_all K11 (by omega)).of_eq (o11 _ (by omega))
  have nown : ∀ (mm : Mem), mm.read (.ptr pb (off + 8) 0) .ptr = some .null → ∀ hb, ¬Owns mm pb off hb :=
    fun mm r hb ow => by unfold Owns at ow; rw [r] at ow; cases ow
  have r8_10 : m10.read (.ptr pb (off + 8) 0) .ptr = some .null := by rw [rd10' 8 .ptr (by simp [ptr_width])]; exact rd6
  have VE11a : VecAt m11a pb off emptyVec [] :=
    VE.of_eq (e11a _ (by omega) (by omega)) fun hb ow => absurd ow (nown _ r8_10 hb)
  have VE11' : VecAt m11' pb off emptyVec [] := VE11a.of_keepsAll K11 I11a.fresh
  have r8_11' : m11'.read (.ptr pb (off + 8) 0) .ptr = some .null := by
    rw [(K11 .null 0).read pb _ 0 .ptr (by omega) (fun _ _ _ e => by cases e), read_of_block_eq (e11a _ (by omega) (by omega))]
    exact r8_10
  have VE11 : VecAt m11 pb off emptyVec [] :=
    VE11'.of_eq (o11 _ (by omega)) fun hb ow => absurd ow (nown _ r8_11' hb)
  have r8_11 : m11.read (.ptr pb (off + 8) 0) .ptr = some .null := by rw [read_of_block_eq (o11 _ (by omega))]; exact r8_11'
  -- `reserve(values.size())`.
  have v011 := mv11 (mv10 v04 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)) (by decide) (by omega)
    (by omega)
  have mc : values.length ≤ maxCount := by simp only [maxCount, ptrdiffMax] at small ⊢; omega
  have R10 := (((((((((Reach.one st1).trans R2).step st3).step st4).step st5).step st6).trans R7).step st8).trans R9).step
    st10
  obtain ⟨n12, r12, m12, ⟨hp12, granted12⟩, ha12⟩ := call_rule_oracle (o := orc) (s := St m11 k11 (F VecFn_2 L11 0 15))
    (dest := none) (reserve_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_rl pb off emptyVec []
      values.length) rfl rfl rfl
    (by simp only [Mem.operands, v011.operand, v8.operand, Res.ok_bind, Res.pure_eq]) found_rs
    ⟨I11.fresh, rfl, VE11, by omega⟩
  have R11' := ((R10.step st11a).trans R11)
  cases r12 with
  | trap => exact hp12.elim
  | unwind e =>
    obtain ⟨gt, he, -, ka, fresh12, dead12, next12⟩ := hp12
    have hs12 := ha12.unwind_eq
    rw [unwindInto_out rfl] at hs12
    have I12 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m m12 L11 := I11.call (KeepsOut.of_all ka) dead12 fresh12 next12
    obtain ⟨kF, freshF, deadF, nextF⟩ := I12.release (fr := F VecFn_2 L11 0 15) rfl
    refine (R11'.trans ⟨n12, hs12⟩).done (r := .unwind e) ⟨rfl, rfl⟩ ⟨⟨fun e0 => ?_, ?_, kF, freshF, deadF, nextF⟩,
      granted12 mc⟩
    · subst e0; simp [emptyVec, TbcDs.Raw.fresh] at gt
    · rcases he with ⟨-, big⟩ | ⟨he, -⟩
      · omega
      · exact he
  | ret rv12 =>
  cases rv12 with
  | some _ => exact hp12.elim
  | none =>
  obtain ⟨k12, hs12⟩ := ha12.ret_ex
  obtain ⟨v1, hres, VA12, mem12, KO12, -, ownsGe12, ld12, fresh12, alive12, next12⟩ := hp12
  have KO12' : KeepsOut m11.next m11 m12 [(.ptr pb off 0, 32)] (fun _ => False) :=
    KeepsOut.clean KO12 fun b _ ow => nown _ r8_11 b ow
  have stR12 : P.step orc { mem := m12, made := k12, stack := [F VecFn_2 L11 0 15], status := .ret none } =
      St m12 k12 (F VecFn_2 L11 0 16) := step_resume rfl
  have hn11 := I11.next
  have apb : ∀ c, c ≠ pb → ∀ r ∈ [(Value.ptr pb off 0, 32)], Apart r.1 c := fun c ne r hr => by
    simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact ne
  have v012 : Val m12 (F VecFn_2 L11 0 16) 0 m.next .ptr (.ptr pb off 0) :=
    (v011.of_keepsOut KO12' (by omega) id (apb _ (by omega))).retarget rfl rfl
  have v512 : Val m12 (F VecFn_2 L11 0 16) 5 m1.next .ptr (.ptr mE.next 0 0) :=
    ((mv11 (mv10 v54 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)) (by decide) (by omega)
      (by omega)).of_keepsOut KO12' (by omega) id (apb _ (by omega))).retarget rfl rfl
  have SA12 : SpanAt m12 mE.next p values.length :=
    ⟨KO12'.owned _ (by omega) id SA11.own,
      by rw [KO12'.read _ _ _ _ (by omega) id (fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact Or.inl (by omega))]; exact SA11.data,
      by rw [KO12'.read _ _ _ _ (by omega) id (fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact Or.inl (by omega))]; exact SA11.count⟩
  have ev12 : m12.operands (F VecFn_2 L11 0 16) [.copy (.var 0), .copy (.«at» 5 0 .ptr), .copy (.«at» 5 8 u64)] =
      .ok (m12, [.ptr pb off 0, p, .int values.length]) := by
    simp only [Mem.operands, v012.operand, op_at (k := 0) v512 SA12.own SA12.data, op_at (k := 8) v512 SA12.own SA12.count,
      Res.ok_bind, Res.pure_eq]
  have rmem : m12.read (.ptr pb off 0) .ptr = some a := by
    rw [mem12, read_of_block_eq (o11 _ (by omega)), (K11 .null 0).read pb _ 0 .ptr (by omega) (fun _ _ _ e => by cases e),
      read_of_block_eq (e11a _ (by omega) (by omega)), show off = off + 0 by rfl, rd10' 0 .ptr (by simp [ptr_width]),
      read_store_disjoint hs6 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [ptr_width]; omega)]
    exact rd5
  have R12 := (R11'.trans ⟨n12, hs12⟩).step stR12
  by_cases e0 : values = []
  · -- No value: `reserve(0)` and `extend` only load.
    subst e0
    have hv1 : v1 = emptyVec := by
      have e1 : emptyVec.reserve ([] : List Int).length = .ok emptyVec := by simp [TbcDs.Vec.reserve, emptyVec, TbcDs.Raw.fresh]
      rw [e1] at hres; cases hres; rfl
    subst hv1
    have I12 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m m12 L11 :=
      I11.loadsP (ld12 (by simp [emptyVec, TbcDs.Raw.fresh]))
    obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := orc) (s := St m12 k12 (F VecFn_2 L11 0 16)) (dest := none)
      (extend_correct P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_g found_c found_e found_s found_dt
        pb off emptyVec [] p []) rfl rfl rfl ev12 found_x ⟨I12.fresh, rfl, VA12, ap, small, fun h => absurd rfl h⟩
    cases r13 with
    | trap => exact hp13.elim
    | unwind _ => obtain ⟨c, -⟩ := hp13; simp [emptyVec, TbcDs.Raw.fresh] at c
    | ret rv13 =>
    cases rv13 with
    | some _ => exact hp13.elim
    | none =>
    obtain ⟨k13, hs13⟩ := ha13.ret_ex
    obtain ⟨v', hext, VA13, mem13, -, ld13, -, -, -⟩ := hp13
    have I13 := I12.loadsP (ld13 rfl)
    have stR13 : P.step orc { mem := m13, made := k13, stack := [F VecFn_2 L11 0 16], status := .ret none } =
        St m13 k13 (F VecFn_2 L11 0 17) := step_resume rfl
    have stE : P.step orc (St m13 k13 (F VecFn_2 L11 0 17)) =
        { mem := m13.release (F VecFn_2 L11 0 17), made := k13, stack := [], status := .ret none } := step_ret_none' rfl
    obtain ⟨kF, freshF, deadF, nextF⟩ := I13.release (fr := F VecFn_2 L11 0 17) rfl
    have relF : ∀ b, b < m.next → (m13.release (F VecFn_2 L11 0 17)).blocks b = m13.blocks b :=
      fun b lt => release_low I13.above lt
    have hv' : v' = emptyVec := by simpa [TbcDs.Vec.extend] using hext.symm
    subst hv'
    have VF : VecAt (m13.release (F VecFn_2 L11 0 17)) pb off emptyVec [] := by
      refine (VA13.of_keepsAll (fun q n' => ?_) (I13.fresh)).of_eq (relF pb plt) fun hb ow => ?_
      · exact (KeepsAll.of_blocks fun c lt => rfl) q n'
      · exfalso
        apply nown m13 _ hb ow
        rw [(ld13 rfl).read pb _ 0 .ptr (by omega), (ld12 (by simp [emptyVec, TbcDs.Raw.fresh])).read pb _ 0 .ptr (by omega)]
        exact r8_11
    refine ((R12.trans ⟨n13, hs13⟩).step stR13 |>.step stE).done (r := .ret none) ⟨rfl, rfl⟩
      ⟨⟨emptyVec, emptyVec, by simp [TbcDs.Vec.reserve, emptyVec, TbcDs.Raw.fresh], hext, by simpa using VF, rfl,
        by rw [read_of_block_eq (relF pb plt), mem13]; exact rmem, kF, fun hb ow => ?_, fun b le alv => ?_, freshF,
        nextF⟩, fun _ _ e => by cases e⟩
    · exfalso
      apply nown _ _ hb ow
      rw [read_of_block_eq (relF pb plt), (ld13 rfl).read pb _ 0 .ptr (by omega),
        (ld12 (by simp [emptyVec, TbcDs.Raw.fresh])).read pb _ 0 .ptr (by omega)]
      exact r8_11
    · rw [deadF b le] at alv; cases alv
  -- Values: `reserve` allocated storage of their number.
  have npos : 0 < values.length := List.length_pos_iff.2 e0
  have gt : emptyVec.raw.cap < values.length := by simpa [emptyVec, TbcDs.Raw.fresh] using npos
  have hv1 := reserve_grown (v := emptyVec) (l := []) ⟨rfl, by simp [emptyVec, TbcDs.Raw.fresh], fun _ => rfl⟩ gt
  rw [hv1] at hres
  cases hres
  obtain ⟨it1, ri1, hi1⟩ := VA12.items
  obtain ⟨hb1, rfl, hne1, ha1⟩ : ∃ hb, it1 = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr m12 hb (grownRaw emptyVec values.length) := by
    rcases hi1 with ⟨-, c0⟩ | hi1
    · have : (grownRaw emptyVec values.length).cap = values.length := rfl
      exfalso; simp only at c0; omega
    · exact hi1
  have le1 : m11.next ≤ hb1 := ownsGe12 gt hb1 ri1
  have lt1 : hb1 < m12.next := ha1.lt fresh12
  have only1 : ∀ b, m11.next ≤ b → (m12.blocks b).alive = true → b = hb1 := fun b le alv => by
    have ow := alive12 b le alv
    unfold Owns at ow; rw [ri1] at ow; cases ow; rfl
  have I12 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m m12 (hb1 :: L11) := Inv.grown I11 KO12' fresh12 only1 le1 lt1
  obtain ⟨⟨sb, so, st, hp, cs, rv⟩, disj⟩ := hval e0
  subst hp
  have slt : sb < m.next := fresh.lt_of_canRead cs
  have outs : ∀ i, i < values.length → ∀ r ∈ [(Value.ptr pb off 0, 32)], Outside r.1 r.2 sb (so + 4 * i) i32 :=
    fun i hi r hr => by
      simp only [List.mem_singleton] at hr; subst hr
      intro _ _ _ e; cases e
      by_cases e : sb = pb
      · obtain ⟨-, h'⟩ := disj sb so st rfl e
        right; rw [i32_width]; omega
      · exact Or.inl e
  have ints12 : IntsAt m12 (.ptr sb so st) values := by
    refine ⟨sb, so, st, rfl, ?_, fun i hi => by rw [I12.keeps.read sb _ st i32 slt id (outs i hi)]; exact rv i hi⟩
    by_cases e : sb = pb
    · subst e
      obtain ⟨e0', -⟩ := disj sb so st rfl rfl
      subst e0'
      exact (I12.keeps.root sb nr plt id root).canRead so
    · exact I12.keeps.can sb so st slt id (apb _ e) cs
  -- `extend(values)`, with room.
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := orc) (s := St m12 k12 (F VecFn_2 L11 0 16)) (dest := none)
    (extend_correct P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_g found_c found_e found_s found_dt
      pb off { raw := grownRaw emptyVec values.length, size := emptyVec.size } [] (.ptr sb so st) values) rfl rfl rfl ev12
    found_x ⟨I12.fresh, rfl, VA12, ap, small, fun _ => ⟨ints12, fun sb' so' st' hb e ow e' => by
      cases e
      exfalso
      have : hb = hb1 := by unfold Owns at ow; rw [ri1] at ow; cases ow; rfl
      omega⟩⟩
  have capv1 : (grownRaw emptyVec values.length).cap = values.length := rfl
  cases r13 with
  | trap => exact hp13.elim
  | unwind _ => obtain ⟨c, -⟩ := hp13; simp [emptyVec, grownRaw] at c
  | ret rv13 =>
  cases rv13 with
  | some _ => exact hp13.elim
  | none =>
  obtain ⟨k13, hs13⟩ := ha13.ret_ex
  obtain ⟨v', hext, VA13, mem13, KO13, -, room13, fresh13, next13⟩ := hp13
  obtain ⟨-, ownIff, dead13⟩ : _ ∧ (∀ hb, Owns m13 pb off hb ↔ Owns m12 pb off hb) ∧ m13.DeadFrom m12.next := by
    rcases room13 with h' | ⟨c, -⟩
    · exact h'
    · simp [emptyVec, grownRaw] at c
  have I13 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m m13 (hb1 :: L11) :=
    I12.call' (KeepsOut.clean (KO13.mono I12.next) fun b lt ow => by
      unfold Owns at ow; rw [ri1] at ow; cases ow; omega) (fun b lt d => KO13.dead b lt d) dead13 fresh13 next13
  have stR13 : P.step orc { mem := m13, made := k13, stack := [F VecFn_2 L11 0 16], status := .ret none } =
      St m13 k13 (F VecFn_2 L11 0 17) := step_resume rfl
  have stE : P.step orc (St m13 k13 (F VecFn_2 L11 0 17)) =
      { mem := m13.release (F VecFn_2 L11 0 17), made := k13, stack := [], status := .ret none } := step_ret_none' rfl
  have hnF : hb1 ∉ L11 := fun hm => by have := I11.below hb1 hm; omega
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := I13.release_but (fr := F VecFn_2 L11 0 17) rfl hnF
  have relpb : (m13.release (F VecFn_2 L11 0 17)).blocks pb = m13.blocks pb :=
    release_low (fun b hb => I13.above b (List.mem_cons_of_mem _ hb)) plt
  obtain ⟨sz', cap'⟩ := extend_shape VA12.rep hext
  have ow13 : Owns m13 pb off hb1 := (ownIff hb1).2 ri1
  have VF : VecAt (m13.release (F VecFn_2 L11 0 17)) pb off v' values := by
    have := VA13.of_eq relpb fun hb ow => by
      unfold Owns at ow ow13; rw [ow13] at ow; cases ow; exact bF
    simpa using this
  refine ((R12.trans ⟨n13, hs13⟩).step stR13 |>.step stE).done (r := .ret none) ⟨rfl, rfl⟩
    ⟨⟨_, v', hv1, hext, VF, by rw [cap']; simp [emptyVec, grownRaw],
      by rw [read_of_block_eq relpb, mem13]; exact rmem, kF, fun hb ow => ?_, fun b le alv => ?_, freshF, nextF⟩,
      fun _ _ e => by cases e⟩
  · have : Owns m13 pb off hb := by unfold Owns at ow ⊢; rwa [read_of_block_eq relpb] at ow
    unfold Owns at this ow13; rw [ow13] at this; cases this; omega
  · by_cases e : b = hb1
    · subst e; unfold Owns; rw [read_of_block_eq relpb]; exact ow13
    · rw [deadF b le e] at alv; cases alv

theorem ctor_correct (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_c : P.find copyFn.name = some copyFn)
    (found_e : P.find emptyFn_3.name = some emptyFn_3) (found_s : P.find sizeFn_3.name = some sizeFn_3)
    (found_dt : P.find dataFn_3.name = some dataFn_3) (found_rl : P.find reallocateFn.name = some reallocateFn)
    (found_rs : P.find reserveFn.name = some reserveFn) (found_x : P.find extendFn.name = some extendFn)
    (pb off : Nat) (a p : Value) (values : List Int) :
    Triple P VecFn_2 (CtorPre pb off a p values) (CtorPost pb off a values) :=
  (ctor_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_g found_c found_e found_s found_dt
    found_rl found_rs found_x pb off a p values).triple fun _ _ _ _ _ h => h.1

/-! ## Over the lowered program -/

/-- What the members of this file call, as the lowered program holds them. -/
structure Finds : Prop where
  malloc : program.find "malloc" = none
  free : program.find "free" = none
  memcpy : program.find "memcpy" = none
  allocate2 : program.find allocateFn_2.name = some allocateFn_2
  allocate : program.find allocateFn.name = some allocateFn
  raw : program.find rawFn.name = some rawFn
  relocate : program.find relocateFn.name = some relocateFn
  deallocate2 : program.find deallocateFn_2.name = some deallocateFn_2
  deallocate : program.find deallocateFn.name = some deallocateFn
  grown : program.find grownCapacityFn.name = some grownCapacityFn
  copy : program.find copyFn.name = some copyFn
  empty : program.find emptyFn_3.name = some emptyFn_3
  size : program.find sizeFn_3.name = some sizeFn_3
  data : program.find dataFn_3.name = some dataFn_3
  reallocate : program.find reallocateFn.name = some reallocateFn
  reserve : program.find reserveFn.name = some reserveFn
  extend : program.find extendFn.name = some extendFn

set_option maxHeartbeats 4000000 in
theorem finds : Finds :=
  ⟨by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel,
    by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel,
    by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel⟩

theorem copy_program (s t : Value) (c : Nat) : Triple program copyFn (CopyPre s t c) (RelocPost s t c) :=
  copy_correct program finds.memcpy s t c

theorem extend_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (p : Value) (values : List Int) :
    Triple program extendFn (ExtendPre pb off v l p values) (ExtendPost pb off v l values) :=
  extend_correct program finds.malloc finds.free finds.memcpy finds.allocate2 finds.allocate finds.raw finds.relocate
    finds.deallocate2 finds.deallocate finds.grown finds.copy finds.empty finds.size finds.data pb off v l p values

/-- Under an oracle that gives every allocation, `extend(values)` returns when the grown count is within the
maximum. -/
theorem extend_grants (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (p : Value) (values : List Int) {o : Oracle}
    (hg : Grants o) (hc : TbcDs.Vec.grown 16 v.raw.cap (v.size + values.length) ≤ maxCount) {m : Mem} {vs : List Value}
    (k : Nat) (h : ExtendPre pb off v l p values m vs) :
    ∃ n w, (program.run o n (extendFn.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := extend_oracle program finds.malloc finds.free finds.memcpy finds.allocate2 finds.allocate
    finds.raw finds.relocate finds.deallocate2 finds.deallocate finds.grown finds.copy finds.empty finds.size finds.data
    pb off v l p values o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hc hg x)

theorem ctor_program (pb off : Nat) (a p : Value) (values : List Int) :
    Triple program VecFn_2 (CtorPre pb off a p values) (CtorPost pb off a values) :=
  ctor_correct program finds.malloc finds.free finds.memcpy finds.allocate2 finds.allocate finds.raw finds.relocate
    finds.deallocate2 finds.deallocate finds.grown finds.copy finds.empty finds.size finds.data finds.reallocate
    finds.reserve finds.extend pb off a p values

/-- Under an oracle that gives every allocation, `Vec(memory, values)` returns. -/
theorem ctor_grants (pb off : Nat) (a p : Value) (values : List Int) {o : Oracle} (hg : Grants o) {m : Mem}
    {vs : List Value} (k : Nat) (h : CtorPre pb off a p values m vs) :
    ∃ n w, (program.run o n (VecFn_2.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := ctor_oracle program finds.malloc finds.free finds.memcpy finds.allocate2 finds.allocate
    finds.raw finds.relocate finds.deallocate2 finds.deallocate finds.grown finds.copy finds.empty finds.size finds.data
    finds.reallocate finds.reserve finds.extend pb off a p values o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hg x)

end TbcHeap.Lowered.VecExtend
