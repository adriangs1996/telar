import TbcHeap.Run
import TbcHeap.OptionInt
import TbcHeap.Lowered.DsInt

/-!
# The lowered `ds::Box<int, SystemAllocator>` against `TbcDs.BoxM`

The theorems are about the functions `tbc-lint --emit-heap` lowers `ds::Box<int, SystemAllocator>`,
`makeBox<int>` and what they call to, as `TbcHeap/Lowered/DsInt.lean` holds them, which the test
`tbc.heap` keeps equal to the lowering of the current code: `SystemAllocator::allocate` and
`deallocate`, lowered from `allocators.cpp`, over `malloc` and `free` as `Extern.run` gives them;
`allocateBytes<SystemAllocator>`; Box's constructor `Box(Value*, Memory&)` (`BoxFn_3`), `makeBox`,
`get`, `drop`, the destructor and `reset`. Each is a `Triple`, composed through `call_rule` from its
callees' triples:

- `allocate_correct`: for an alignment no larger than `max_align_t`'s, `allocate` returns what `malloc`
  gives, a fresh heap block of the size or null, and changes nothing else (`Alloc`).
- `deallocate_correct`: `deallocate` frees a heap block through `free`, or does nothing with null
  (`Free`).
- `allocateBytes_correct`: a fresh block, or `std::bad_alloc` unwinding with nothing allocated.
- `ctor_correct`: the constructor stores the value and the allocator, and writes only its 16 bytes.
- `makeBox_correct`: on `malloc`'s success the result is a `Box` modeled by `BoxM.make y`, its value
  in a fresh heap block of 4 bytes holding `y`; on `malloc`'s null, `std::bad_alloc` unwinds out of it
  with every block as it was but the result's bytes, which Clang passes `dead_on_unwind`, and none
  allocated, so nothing leaks. `TbcDs`'s `BoxM.make` cannot fail:
  that half of the theorem is new specification, the model's silence on allocation made explicit.
  The argument lies in another block than the result, which Clang passes `sret noalias`.
  `makeBox_oracle` adds that under an oracle that `Grants` it does not throw, as it asks `malloc` for 4
  bytes; `makeBox_grants` states it of `program`: it returns.
  The `try`/`catch (...)` around `std::construct_at` is never entered: `construct_at<int>` never
  throws, by its own triple.
- `get_correct`: `get` returns the value's block exactly when `BoxM.get` gives a value, which a load
  through it reads; traps exactly when `BoxM.get` traps; only reads.
- `drop_correct`, `reset_correct`: the `Box` is modeled by what `BoxM.drop` gives, null, its allocator
  as it was; the value's block, ended by `std::destroy_at`, is freed through `free`; nothing else below
  the call changes but `this`'s 16 bytes (`KeepsBut`). `dtor_correct` states the same but of the object's
  own bytes, which Clang marks `dead_on_return(16)`, so that what the destructor stores in them may be
  dropped: `BoxM.drop`'s result is the model's alone (`DtorPost`).
- `exchange_correct`: `std::exchange(p, nullptr)`, through libc++'s `std::__exchange`, returns the old
  pointer and leaves null, writing only those 8 bytes.
- `moveAssign_correct`: `operator=(Box&&)` from itself changes nothing; from another `Box`, apart from
  it, `this` is modeled by what `BoxM.moveFrom` gives, holding the other's value, the other is null,
  and `this`'s old value is freed. `moveAssign_takes_first` states, of the term, that the call of
  `exchange` comes before that of `drop`: the order the review's use-after-free fixed. For `Box<int>`
  the other cannot live in the value `drop` frees, a 4-byte block, so the triple alone does not tell
  the orders apart; the order matters for a `Box` of a type that holds a `Box`, which is not lowered.

The representation is `BoxAt`: `value_` at `this`, null or the start of a heap block holding the
`int` (`HeapInt`); `memory_` at `this + 8`. `this`, and the result's place in `makeBox`, are the
root of a block of the caller, a local or an allocation it owns, not a reborrow of one: what a tag
that is not the root may do after another tag reads its block is Tree Borrows', which these theorems
do not follow across calls.
-/

namespace TbcHeap.Lowered.BoxInt

open TbcCore (Res)
open TbcHeap.Lowered.DsInt

abbrev u64 : MemTy := .int ⟨64, false⟩

/-! ## `SystemAllocator::allocate` -/

/-- An allocation from `m` that left `m'` and gave `v`: every block below `m.next` as it was; and either
`v` null and no block from `m.next` on alive, or `v` the start of a fresh heap block of `n` bytes,
reached only through its root, the only one from `m.next` on alive. -/
structure Alloc (m m' : Mem) (n : Nat) (v : Value) : Prop where
  low : ∀ b, b < m.next → m'.blocks b = m.blocks b
  fresh : m'.Fresh
  next : m.next ≤ m'.next
  result : (v = .null ∧ m'.DeadFrom m.next) ∨
    ∃ hb, m.next ≤ hb ∧ v = .ptr hb 0 0 ∧ m'.blocks hb = Blk.fresh .heap n ∧
      ∀ b, m.next ≤ b → b ≠ hb → (m'.blocks b).alive = false
  /-- `malloc` gives no block larger than `PTRDIFF_MAX`. -/
  small : v ≠ .null → n ≤ ptrdiffMax

/-- What `allocate(size, alignment)` needs: a fresh memory, a size, and an alignment no larger than
`max_align_t`'s, 8 on this target. -/
def AllocPre (n a : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.int n, .int a] ∧ 0 ≤ n ∧ n < 2 ^ 64 ∧ 0 ≤ a ∧ a ≤ 8

/-- It returns what `malloc(size)` gives, null or a fresh block of `size` bytes, and changes nothing
else; it neither traps nor throws. -/
def AllocPost (n : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => Alloc m m' n.toNat v
  | _, _ => False

/-- `allocate`'s triple, and an oracle that `Grants` gives a block of at most `PTRDIFF_MAX` bytes. -/
theorem allocate_oracle (P : Program) (nf : P.find "malloc" = none) (n a : Int) :
    TripleO P allocateFn_2 (AllocPre n a)
      (fun o m vs r m' => AllocPost n m vs r m' ∧ (Grants o → n.toNat ≤ ptrdiffMax → r ≠ .ret (some .null))) := by
  intro orc m vs k ⟨fresh, hvs, n0, n1, a0, a1⟩
  subst hvs
  have acc : allocateFn_2.accepts [.int n, .int a] = true := by
    simp [Func.accepts, allocateFn_2, MemTy.admits, TbcCore.IntTy.holds]
    omega
  let N := m.next
  let mE := (m.allocLocals allocateFn_2.locals [.int n, .int a]).1
  let fr : Frame := { func := allocateFn_2, locals := List.range' N 8 }
  have hcall : allocateFn_2.call m [.int n, .int a] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 8 := allocLocals_next _ _ _
  have lowE : ∀ b, (b < N ∨ N + 8 ≤ b) → mE.blocks b = m.blocks b := fun b h => allocLocals_other _ _ _ b h
  have e0 := allocLocals_at m allocateFn_2.locals [.int n, .int a] 0 _ rfl
  have e1 := allocLocals_at m allocateFn_2.locals [.int n, .int a] 1 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE u64 (.int n) N e0
  obtain ⟨own1, -, rd1⟩ := param_block mE u64 (.int a) (N + 1) e1
  have freshE : mE.Fresh := fresh.allocLocals _ _
  have confE : Confined N mE fr.locals :=
    Confined.of_fresh freshE fun b le lt => by
      rw [nextE] at lt; simp only [fr, List.mem_range'_1]; omega
  -- `live 2` and `alignment <= 8` into it.
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» bool.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr1], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val bool) (by simp [fr, List.range']) rfl)
  have low1 : ∀ b, b ≠ N + 2 → b ≠ N + 8 → m1.blocks b = mE.blocks b := fun b n2 n8 => by
    rw [Mem.alloc_other _ _ (by simp [nextE]; exact n8), Mem.endBlock_other _ n2]
  have own11 : m1.Own (N + 1) := Mem.Own.of_block_eq (low1 _ (by omega) (by omega)) own1
  have rd11 : m1.read (.ptr (N + 1) 0 0) u64 = some (.int a) := by
    rw [read_of_block_eq (low1 _ (by omega) (by omega))]; exact rd1
  have own18 : m1.Own (N + 8) := by have := Mem.own_alloc_fresh (mE.endBlock (N + 2)) .«local» bool.width; simpa [nextE] using this
  have size18 : (m1.blocks (N + 8)).size = bool.width := by have := size_fresh (mE.endBlock (N + 2)) .«local» bool.width; simpa [nextE] using this
  have at1 : fr1.At 1 (N + 1) u64 := ⟨by simp [fr1, fr, List.range', Frame.next], rfl⟩
  have at2 : fr1.At 2 (N + 8) bool := ⟨by simp [fr1, fr, List.range', Frame.next, nextE], rfl⟩
  have le8 : TbcCore.BinOp.eval .le ⟨64, false⟩ a 8 = .ok 1 := by
    simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap]
    simp
    rw [Int.emod_eq_of_lt a0 (by omega)]
    simp [a1]
  obtain ⟨m2, hs2, own28, rd28, -, n2, o2⟩ := store_own (off := 0) (ty := bool) (v := .int 1) own18 (by rw [size18]; simp) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop (int_var at1 own11 rd11) rfl le8) (write_var at2 hs2))
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr1.next.jump 1], status := .running } := by
    have := step_branch (P := P) (o := orc) (k := k) (more := []) (fr := fr1.next) (blk := allocateFn_2.blocks[0])
      (c := .copy (.var 2)) (yes := 1) (no := 2) rfl rfl rfl (int_var at2.next own28 rd28)
    simpa using this
  -- `live 3` and `malloc(size)` into it.
  have next2 : m2.next = N + 9 := by rw [n2]; simp [m1, nextE]
  let fr3 := fr1.next.jump 1
  let m3 := (m2.endBlock (N + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 3 m2.next }.next
  have step4 : P.step orc { mem := m2, made := k, stack := [fr3], status := .running } =
      { mem := m3, made := k, stack := [fr4], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by simp [fr3, fr1, fr, List.range', Frame.next, Frame.jump]) rfl)
  have low3 : ∀ b, b ≠ N + 3 → b ≠ N + 9 → m3.blocks b = m2.blocks b := fun b n3 n9 => by
    rw [Mem.alloc_other _ _ (by simp [next2]; exact n9), Mem.endBlock_other _ n3]
  have low12 : ∀ b, b ≠ N + 8 → m2.blocks b = m1.blocks b := fun b ne => o2 b ne
  have own30 : m3.Own N := by
    refine Mem.Own.of_block_eq ?_ own0
    rw [low3 _ (by omega) (by omega), low12 _ (by omega), low1 _ (by omega) (by omega)]
  have rd30 : m3.read (.ptr N 0 0) u64 = some (.int n) := by
    rw [read_of_block_eq (b := N) (m := mE) (by rw [low3 _ (by omega) (by omega), low12 _ (by omega),
      low1 _ (by omega) (by omega)])]
    exact rd0
  have at40 : fr4.At 0 N u64 := ⟨by simp [fr4, fr3, fr1, fr, List.range', Frame.next, Frame.jump], rfl⟩
  have at43 : fr4.At 3 (N + 9) .ptr := ⟨by simp [fr4, fr3, fr1, fr, List.range', Frame.next, Frame.jump, next2], rfl⟩
  have own39 : m3.Own (N + 9) := by have := Mem.own_alloc_fresh (m2.endBlock (N + 3)) .«local» MemTy.ptr.width; simpa [next2] using this
  have size39 : (m3.blocks (N + 9)).size = MemTy.ptr.width := by have := size_fresh (m2.endBlock (N + 3)) .«local» MemTy.ptr.width; simpa [next2] using this
  have next3 : m3.next = N + 10 := by simp [m3, next2]
  have eval5 : m3.operands fr4 [.copy (.var 0)] = .ok (m3, [.int n]) := by
    simp only [Mem.operands, operand_var at40 own30 rd30, Res.ok_bind, Res.pure_eq]
  have fresh3 : m3.Fresh := ((((freshE.endBlock _).alloc _).store hs2).endBlock _).alloc _
  have conf3 : Confined N m3 fr4.locals := by
    have c1 : Confined N m1 (fr.locals.set 2 mE.next) := confE.live (by simp [fr, List.range']) _
    have c2 : Confined N m2 (fr.locals.set 2 mE.next) := c1.of_alive (alive_store hs2)
    exact c2.live (x := 3) (by simp [fr, List.range']) _
  have lowF : ∀ b, b < N → m3.blocks b = m.blocks b := fun b lt => by
    rw [low3 _ (by omega) (by omega), low12 _ (by omega), low1 _ (by omega) (by omega), lowE _ (Or.inl lt)]
  -- What `malloc` does, as the oracle says, and the rest of the run.
  have finish : ∀ (m4 : Mem) (k' : Nat) (v : Value), m4.Own (N + 9) → (m4.blocks (N + 9)).size = 8 →
      MemTy.ptr.admits v = true → m4.Fresh → m4.next ≥ N + 10 →
      (∀ b, b < N → m4.blocks b = m.blocks b) → Confined N m4 ((N + 10) :: fr4.locals) →
      P.step orc { mem := m3, made := k, stack := [fr4], status := .running } =
        { mem := m4, made := k', stack := [fr4], status := .ret (some v) } →
      ∃ mF, P.run orc 7 (allocateFn_2.call m [.int n, .int a] k) =
          { mem := mF, made := k', stack := [], status := .ret (some v) } ∧
        (∀ b, b < N → mF.blocks b = m.blocks b) ∧ mF.Fresh ∧ N ≤ mF.next ∧
        (∀ b, N ≤ b → b ≠ N + 10 → (mF.blocks b).alive = false) ∧
        (∀ b, (b = N + 10) → mF.blocks b = m4.blocks b) := by
    intro m4 k' v own4 size4 adm fresh4 next4 low4 conf4 step5
    obtain ⟨m5, hs5, own5, rd5, -, n5, o5⟩ := store_own (off := 0) (ty := .ptr) (v := v) own4 (by simp [size4, MemTy.width]) adm
    have step6 : P.step orc { mem := m4, made := k', stack := [fr4], status := .ret (some v) } =
        { mem := m5, made := k', stack := [fr4.next], status := .running } :=
      step_resume_some rfl (write_var at43 hs5)
    have step7 : P.step orc { mem := m5, made := k', stack := [fr4.next], status := .running } =
        { mem := m5.release fr4.next, made := k', stack := [], status := .ret (some v) } :=
      step_ret rfl rfl rfl (operand_var at43.next own5 rd5)
    refine ⟨m5.release fr4.next, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · rw [hcall]
      show P.step orc (P.step orc (P.step orc (P.step orc (P.step orc (P.step orc (P.step orc _)))))) = _
      rw [step1, step2, step3, step4, step5, step6, step7]
    · intro b lt
      rw [Mem.release_other _ _ (by simp [fr4, fr3, fr1, fr, List.range', Frame.next, Frame.jump, next2, nextE] <;> omega),
        o5 b (by omega), low4 b lt]
    · exact (fresh4.store hs5).release _
    · rw [Mem.release_next, n5]; omega
    · have : Confined N m5 ((N + 10) :: fr4.next.locals) := conf4.of_alive (alive_store hs5)
      exact this.release_but
    · intro b e
      subst e
      rw [Mem.release_other _ _ (by simp [fr4, fr3, fr1, fr, List.range', Frame.next, Frame.jump, next2, nextE] <;> omega),
        o5 _ (by omega)]
  have hn : (0 : Int) ≤ n := n0
  by_cases ok : orc k n.toNat = true ∧ n.toNat ≤ ptrdiffMax
  · -- A fresh heap block, at `m3.next`.
    let m4 := m3.alloc (Blk.fresh .heap n.toNat)
    have hr : Extern.run orc k m3 .malloc [.int n] = .ok (m4, k + 1, some (.ptr m3.next 0 0)) := by
      simp [Extern.run, hn, ok, m4]
    have step5 := step_extern (P := P) (o := orc) (more := []) (fr := fr4) (dest := some (.var 3)) rfl nf rfl eval5 hr
    have own4 : m4.Own (N + 9) := Mem.Own.of_block_eq (Mem.alloc_other _ _ (by omega)) own39
    obtain ⟨mF, hrun, lowF', freshF, nextF, deadF, hbF⟩ := finish m4 (k + 1) (.ptr m3.next 0 0) own4
      (by rw [Mem.alloc_other _ _ (by omega)]; exact size39) rfl (fresh3.alloc _) (by simp [m4, next3])
      (fun b lt => by rw [Mem.alloc_other _ _ (by omega)]; exact lowF b lt)
      (by have := conf3.alloc (Blk.fresh .heap n.toNat); rwa [next3] at this) step5
    refine ⟨7, .ret (some (.ptr m3.next 0 0)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    refine ⟨⟨lowF', freshF, nextF, Or.inr ⟨N + 10, by omega, by rw [next3], ?_, deadF⟩, fun _ => ok.2⟩,
      fun _ _ e => by cases e⟩
    rw [hbF _ rfl, ← next3, Mem.alloc_same]
  · let m4 := m3
    have hr : Extern.run orc k m3 .malloc [.int n] = .ok (m3, k + 1, some .null) := by
      have ok' : ¬(orc k n.toNat = true ∧ n.toNat ≤ ptrdiffMax) := ok
      simp only [Extern.run, hn, ite_true, ok', ite_false]
    have step5 := step_extern (P := P) (o := orc) (more := []) (fr := fr4) (dest := some (.var 3)) rfl nf rfl eval5 hr
    obtain ⟨mF, hrun, lowF', freshF, nextF, deadF, hbF⟩ := finish m3 (k + 1) .null own39 size39 rfl fresh3
      (by omega) lowF (by
        intro b le al
        exact List.mem_cons_of_mem _ (conf3 b le al)) step5
    refine ⟨7, .ret (some .null), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    refine ⟨⟨lowF', freshF, nextF, Or.inl ⟨rfl, fun b le => ?_⟩, fun h => absurd rfl h⟩,
      fun hg hn _ => ok ⟨hg k _, hn⟩⟩
    by_cases e : b = N + 10
    · rw [hbF _ e, e]
      exact fresh3 _ (by omega)
    · exact deadF b le e

theorem allocate_correct (P : Program) (nf : P.find "malloc" = none) (n a : Int) :
    Triple P allocateFn_2 (AllocPre n a) (AllocPost n) :=
  (allocate_oracle P nf n a).triple fun _ _ _ _ _ h => h.1

/-! ## `SystemAllocator::deallocate` -/

/-- A free of `p` from `m` that left `m'`: below `m.next`, every block but `p`'s as it was, and `p`'s
ended, when `p` is not null; and no block from `m.next` on alive. -/
structure Free (m m' : Mem) (p : Value) : Prop where
  low : ∀ b, b < m.next → Apart p b → m'.blocks b = m.blocks b
  freed : ∀ hb off t, p = .ptr hb off t → (m'.blocks hb).alive = false
  kind : ∀ b, b < m.next → (m'.blocks b).kind = (m.blocks b).kind
  fresh : m'.Fresh
  next : m.next ≤ m'.next
  dead : m'.DeadFrom m.next

/-- What `deallocate(pointer, size, alignment)` needs: a fresh memory, and `pointer` null or the start
of a live heap block, through a tag that may write it, as `allocate` gives. -/
def FreePre (p : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ ∃ s a : Int, vs = [p, .int s, .int a] ∧ 0 ≤ s ∧ s < 2 ^ 64 ∧ 0 ≤ a ∧ a < 2 ^ 64 ∧
    (p = .null ∨ ∃ hb t, p = .ptr hb 0 t ∧ (m.blocks hb).kind = .heap ∧ m.CanWrite p)

/-- It frees the block, through `free`'s semantics; it neither traps nor throws. -/
def FreePost (p : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => Free m m' p
  | _, _ => False

theorem deallocate_correct (P : Program) (nf : P.find "free" = none) (p : Value) :
    Triple P deallocateFn_2 (FreePre p) (FreePost p) := by
  intro orc m vs k ⟨fresh, s, a, hvs, s0, s1, a0, a1, hp⟩
  subst hvs
  have adm : MemTy.ptr.admits p = true := by
    rcases hp with rfl | ⟨hb, t, rfl, -⟩ <;> rfl
  have acc : deallocateFn_2.accepts [p, .int s, .int a] = true := by
    simp [Func.accepts, deallocateFn_2, adm]
    simp [MemTy.admits, TbcCore.IntTy.holds]
    omega
  let N := m.next
  let mE := (m.allocLocals deallocateFn_2.locals [p, .int s, .int a]).1
  let fr : Frame := { func := deallocateFn_2, locals := List.range' N 3 }
  have hcall : deallocateFn_2.call m [p, .int s, .int a] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 3 := allocLocals_next _ _ _
  have lowE : ∀ b, (b < N ∨ N + 3 ≤ b) → mE.blocks b = m.blocks b := fun b h => allocLocals_other _ _ _ b h
  have e0 := allocLocals_at m deallocateFn_2.locals [p, .int s, .int a] 0 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr p N e0 (Func.accepts_admits (i := 0) acc rfl rfl)
  have freshE : mE.Fresh := fresh.allocLocals _ _
  have at0 : fr.At 0 N .ptr := ⟨by simp [fr, List.range'], rfl⟩
  have eval : mE.operands fr [.copy (.var 0)] = .ok (mE, [p]) := by
    simp only [Mem.operands, operand_var at0 own0 rd0, Res.ok_bind, Res.pure_eq]
  have conf : ∀ m' : Mem, m'.Fresh → m'.next = N + 3 → (m'.release fr).DeadFrom N := fun m' f e =>
    Confined.release (Confined.of_fresh f fun b le lt => by rw [e] at lt; simp only [fr, List.mem_range'_1]; omega)
  have finish : ∀ m' : Mem, Extern.run orc k mE .free [p] = .ok (m', k, none) →
      P.run orc 3 (deallocateFn_2.call m [p, .int s, .int a] k) =
        { mem := m'.release fr.next, made := k, stack := [], status := .ret none } := by
    intro m' hr
    rw [hcall]
    show P.step orc (P.step orc (P.step orc _)) = _
    rw [step_extern (dest := none) rfl nf rfl eval hr, step_resume rfl]
    exact step_ret_none rfl rfl rfl
  rcases hp with rfl | ⟨hb, t, rfl, heap, w⟩
  · have hr : Extern.run orc k mE .free [.null] = .ok (mE, k, none) := rfl
    refine ⟨3, .ret none, by rw [finish _ hr]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [finish _ hr]
    have rel : ∀ b, b < N → (mE.release fr.next).blocks b = m.blocks b := fun b lt => by
      rw [Mem.release_other _ _ (by simp [fr, Frame.next, List.mem_range'_1]; omega), lowE _ (Or.inl lt)]
    exact ⟨fun b lt _ => rel b lt, fun _ _ _ e => (by cases e), fun b lt => by rw [rel b lt], freshE.release _,
      by simp [nextE, N], conf _ freshE nextE⟩
  · have hlt : hb < N := fresh.lt_of_canRead w.canRead
    have wE : mE.CanWrite (.ptr hb 0 t) := canWrite_of_block_eq (lowE _ (Or.inl hlt)) w
    obtain ⟨a', ha, -, -⟩ := Blk.access_write wE.alive (by obtain ⟨_, _, _, e, -, c⟩ := wE; cases e; exact c)
    have heapE : (mE.blocks hb).kind = .heap := by rw [lowE _ (Or.inl hlt)]; exact heap
    have hr : Extern.run orc k mE .free [.ptr hb 0 t] = .ok (mE.set hb { a' with alive := false }, k, none) := by
      simp [Extern.run, heapE, ha, Res.ofOption]
    refine ⟨3, .ret none, by rw [finish _ hr]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [finish _ hr]
    have fresh' : (mE.set hb { a' with alive := false }).Fresh := freshE.set fun h => by cases h
    refine ⟨fun b lt ap => ?_, fun _ _ _ e => ?_, fun b lt => ?_, fresh'.release _, by simp [nextE, N],
      conf _ fresh' (by simp [nextE])⟩
    · rw [Mem.release_other _ _ (by simp [fr, Frame.next, List.mem_range'_1]; omega),
        Mem.set_other _ _ (ap _ _ _ rfl), lowE _ (Or.inl lt)]
    · cases e
      rw [Mem.release_other _ _ (by simp [fr, Frame.next, List.mem_range'_1]; omega), Mem.set_same]
    · rw [Mem.release_other _ _ (by simp [fr, Frame.next, List.mem_range'_1]; omega)]
      by_cases e : b = hb
      · rw [e, Mem.set_same, ← lowE _ (Or.inl hlt)]; exact (Blk.access_kind ha : a'.kind = _)
      · rw [Mem.set_other _ _ e, lowE _ (Or.inl lt)]

/-! ## `allocateBytes<SystemAllocator>` -/

/-- What an allocation from `m` leaves of the blocks a frame keeps alive from `N`: none more when it
gives null; the block it gives, when it gives one. -/
theorem Alloc.confined {N : Nat} {l : List Nat} {m m' : Mem} {n : Nat} {v : Value} (h : Alloc m m' n v)
    (c : Confined N m l) :
    (v = .null ∧ Confined N m' l) ∨
      ∃ hb, v = .ptr hb 0 0 ∧ m.next ≤ hb ∧ m'.blocks hb = Blk.fresh .heap n ∧ Confined N m' (hb :: l) := by
  rcases h.result with ⟨rfl, dead⟩ | ⟨hb, le, rfl, blk, dead⟩
  · refine Or.inl ⟨rfl, fun b le' al => ?_⟩
    by_cases lt : b < m.next
    · rw [h.low b lt] at al; exact c b le' al
    · rw [dead b (by omega)] at al; cases al
  · refine Or.inr ⟨hb, rfl, le, blk, fun b le' al => ?_⟩
    by_cases lt : b < m.next
    · rw [h.low b lt] at al; exact List.mem_cons_of_mem _ (c b le' al)
    · by_cases e : b = hb
      · exact e ▸ List.mem_cons_self
      · rw [dead b (by omega) e] at al; cases al

/-- What `allocateBytes(memory, size, alignment)` needs: as `allocate`, with any `memory`, which the
static call reads but does not use. -/
def BytesPre (q : Value) (n a : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [q, .int n, .int a] ∧ MemTy.ptr.admits q = true ∧ 0 ≤ n ∧ n < 2 ^ 64 ∧ 0 ≤ a ∧ a ≤ 8

/-- It returns a fresh block of `size` bytes, or throws `std::bad_alloc` with nothing allocated: the
`throw` when `allocate` gives null. It never traps. -/
def BytesPost (n : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => Alloc m m' n.toNat v ∧ v ≠ .null
  | .unwind e, m' => e = "std::bad_alloc" ∧ Alloc m m' n.toNat .null
  | _, _ => False

/-- `allocateBytes`'s triple, and an oracle that `Grants` gives a block of at most `PTRDIFF_MAX` bytes:
then it does not throw. -/
theorem allocateBytes_oracle (P : Program) (nf : P.find "malloc" = none)
    (found : P.find allocateFn_2.name = some allocateFn_2) (q : Value) (n a : Int) :
    TripleO P allocateBytesFn (BytesPre q n a)
      (fun o m vs r m' => BytesPost n m vs r m' ∧ (n.toNat ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, adm, n0, n1, a0, a1⟩
  subst hvs
  have acc : allocateBytesFn.accepts [q, .int n, .int a] = true := by
    simp [Func.accepts, allocateBytesFn, adm]
    simp [MemTy.admits, TbcCore.IntTy.holds]
    omega
  let N := m.next
  let mE := (m.allocLocals allocateBytesFn.locals [q, .int n, .int a]).1
  let fr : Frame := { func := allocateBytesFn, locals := List.range' N 5 }
  have hcall : allocateBytesFn.call m [q, .int n, .int a] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 5 := allocLocals_next _ _ _
  have lowE : ∀ b, (b < N ∨ N + 5 ≤ b) → mE.blocks b = m.blocks b := fun b h => allocLocals_other _ _ _ b h
  have e1 := allocLocals_at m allocateBytesFn.locals [q, .int n, .int a] 1 _ rfl
  have e2 := allocLocals_at m allocateBytesFn.locals [q, .int n, .int a] 2 _ rfl
  obtain ⟨own1, -, rd1⟩ := param_block mE u64 (.int n) (N + 1) e1
  obtain ⟨own2, -, rd2⟩ := param_block mE u64 (.int a) (N + 2) e2
  have freshE : mE.Fresh := fresh.allocLocals _ _
  have confE : Confined N mE fr.locals :=
    Confined.of_fresh freshE fun b le lt => by rw [nextE] at lt; simp only [fr, List.mem_range'_1]; omega
  -- `live 3`, then `allocate(size, alignment)` into it.
  let m1 := (mE.endBlock (N + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 3 mE.next }.next
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr1], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by simp [fr, List.range']) rfl)
  have low1 : ∀ b, b ≠ N + 3 → b ≠ N + 5 → m1.blocks b = mE.blocks b := fun b n3 n5 => by
    rw [Mem.alloc_other _ _ (by simp [nextE]; exact n5), Mem.endBlock_other _ n3]
  have next1 : m1.next = N + 6 := by simp [m1, nextE]
  have at1 : fr1.At 1 (N + 1) u64 := ⟨by simp [fr1, fr, List.range', Frame.next], rfl⟩
  have at2 : fr1.At 2 (N + 2) u64 := ⟨by simp [fr1, fr, List.range', Frame.next], rfl⟩
  have at3 : fr1.At 3 (N + 5) .ptr := ⟨by simp [fr1, fr, List.range', Frame.next, nextE], rfl⟩
  have eval : m1.operands fr1 [.copy (.var 1), .copy (.var 2)] = .ok (m1, [.int n, .int a]) := by
    simp only [Mem.operands, operand_var at1 (Mem.Own.of_block_eq (low1 _ (by omega) (by omega)) own1)
      (by rw [read_of_block_eq (low1 _ (by omega) (by omega))]; exact rd1),
      operand_var at2 (Mem.Own.of_block_eq (low1 _ (by omega) (by omega)) own2)
      (by rw [read_of_block_eq (low1 _ (by omega) (by omega))]; exact rd2), Res.ok_bind, Res.pure_eq]
  have fresh1 : m1.Fresh := (freshE.endBlock _).alloc _
  have own15 : m1.Own (N + 5) := by
    have := Mem.own_alloc_fresh (mE.endBlock (N + 3)) .«local» MemTy.ptr.width; simpa [nextE] using this
  have size15 : (m1.blocks (N + 5)).size = 8 := by
    rw [show N + 5 = mE.next from nextE.symm]; exact size_fresh _ _ _
  have conf1 : Confined N m1 (fr.locals.set 3 mE.next) := confE.live (by simp [fr, List.range']) _
  obtain ⟨n2, r2, m2, hpost, hafter⟩ :=
    call_rule_oracle (o := orc) (s := { mem := m1, made := k, stack := [fr1], status := .running })
      (allocate_oracle P nf n a) rfl rfl rfl eval found ⟨fresh1, rfl, n0, n1, a0, a1⟩
  obtain ⟨hpost, granted⟩ := hpost
  cases r2 with
  | trap => exact hpost.elim
  | unwind e => exact hpost.elim
  | ret rv =>
  cases rv with
  | none => exact hpost.elim
  | some v =>
  have al : Alloc m1 m2 n.toNat v := hpost
  generalize hs2 : P.run orc n2 { mem := m1, made := k, stack := [fr1], status := .running } = s2 at hafter
  obtain ⟨sm2, k2, sstack2, sstatus2⟩ := s2
  obtain ⟨hm2, rfl, rfl⟩ := hafter
  simp only at hm2
  subst sm2
  -- The value goes to `storage`.
  have adm2 : MemTy.ptr.admits v = true := by
    rcases al.result with ⟨rfl, -⟩ | ⟨hb, -, rfl, -⟩ <;> rfl
  have own25 : m2.Own (N + 5) := Mem.Own.of_block_eq (al.low _ (by omega)) own15
  obtain ⟨m3, hs3, own35, rd35, -, n3, o3⟩ :=
    store_own (off := 0) (ty := .ptr) (v := v) own25 (by rw [al.low _ (by omega), size15]; simp [MemTy.width]) adm2
  have stepR : P.step orc { mem := m2, made := k2, stack := [fr1], status := .ret (some v) } =
      { mem := m3, made := k2, stack := [fr1.next], status := .running } :=
    step_resume_some rfl (write_var at3 hs3)
  -- `live 4` and `storage == nullptr` into it.
  let fr2 := fr1.next
  let m4 := (m3.endBlock (N + 4)).alloc (Blk.fresh .«local» bool.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 4 m3.next }.next
  have step4 : P.step orc { mem := m3, made := k2, stack := [fr2], status := .running } =
      { mem := m4, made := k2, stack := [fr3], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val bool) (by simp [fr2, fr1, fr, List.range', Frame.next]) rfl)
  have next2 : m1.next ≤ m2.next := al.next
  have low4 : ∀ b, b ≠ N + 4 → b ≠ m3.next → m4.blocks b = m3.blocks b := fun b n4 nn => by
    rw [Mem.alloc_other _ _ (by simpa using nn), Mem.endBlock_other _ n4]
  have at35 : fr3.At 3 (N + 5) .ptr := ⟨by simp [fr3, fr2, fr1, fr, List.range', Frame.next, nextE], rfl⟩
  have at34 : fr3.At 4 m3.next bool := ⟨by simp [fr3, fr2, fr1, fr, List.range', Frame.next], rfl⟩
  have own45 : m4.Own (N + 5) := Mem.Own.of_block_eq (low4 _ (by omega) (by rw [n3]; omega)) own35
  have rd45 : m4.read (.ptr (N + 5) 0 0) .ptr = some v := by
    rw [read_of_block_eq (low4 _ (by omega) (by rw [n3]; omega))]; exact rd35
  have own4n : m4.Own m3.next := Mem.own_alloc_fresh _ _ _
  have size4n : (m4.blocks m3.next).size = bool.width := size_fresh _ _ _
  have fresh4 : m4.Fresh := (((al.fresh.store hs3).endBlock _).alloc _)
  -- The blocks alive from `N` on: the frame's, and the one `allocate` gave, if any.
  have confA := al.confined conf1
  -- The comparison, and the rest of the run, on both outcomes of `allocate`.
  have cmp : ∃ c : Int, m4.ptrCmp .eq v .null = .ok c ∧ (c = 0 ↔ v ≠ .null) := by
    rcases al.result with ⟨rfl, -⟩ | ⟨hb, le, rfl, blk, -⟩
    · exact ⟨1, rfl, by simp⟩
    · refine ⟨0, ?_, by simp⟩
      have alive : (m4.blocks hb).alive = true := by
        have lt : hb < m2.next := Nat.lt_of_not_le fun h => by
          have := al.fresh hb h; rw [blk] at this; cases this
        rw [low4 _ (by omega) (by rw [n3]; omega), o3 _ (by omega), blk]; rfl
      simp [Mem.ptrCmp, ptrEq_ptr_null alive]
  obtain ⟨c, hc, hc0⟩ := cmp
  obtain ⟨m5, hs5, own5, rd5, -, n5, o5⟩ :=
    store_own (off := 0) (ty := bool) (v := .int c) own4n (by rw [size4n]; simp) (by
      rcases al.result with ⟨rfl, -⟩ | ⟨hb, -, rfl, -⟩
      · simp [Mem.ptrCmp, Mem.ptrEq] at hc; subst hc; rfl
      · have : c = 0 := hc0.2 (by simp); subst this; rfl)
  have step5 : P.step orc { mem := m4, made := k2, stack := [fr3], status := .running } =
      { mem := m5, made := k2, stack := [fr3.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_ptrcmp (operand_var at35 own45 rd45) operand_null hc) (write_var at34 hs5))
  have step6 : P.step orc { mem := m5, made := k2, stack := [fr3.next], status := .running } =
      { mem := m5, made := k2, stack := [fr3.next.jump (if c = 0 then 2 else 1)], status := .running } :=
    step_branch rfl rfl rfl (int_var at34.next own5 rd5)
  have hrun : ∀ j, P.run orc (1 + n2 + 1 + 3 + j) (allocateBytesFn.call m [q, .int n, .int a] k) =
      P.run orc j { mem := m5, made := k2, stack := [fr3.next.jump (if c = 0 then 2 else 1)], status := .running } := by
    intro j
    rw [hcall, show 1 + n2 + 1 + 3 + j = 1 + (n2 + (1 + (3 + j))) by omega, run_add, run_one, step1, run_add, hs2,
      run_add, run_one, stepR, run_add, run_three, step4, step5, step6]
  have locF : (fr3.next.jump (if c = 0 then 2 else 1)).locals = [N, N + 1, N + 2, N + 5, m3.next] := by
    simp [fr3, fr2, fr1, fr, List.range', Frame.next, Frame.jump, nextE]
  have lowF : ∀ b, b < N → (m5.release (fr3.next.jump (if c = 0 then 2 else 1))).blocks b = m.blocks b := by
    intro b lt
    rw [Mem.release_other _ _ (by rw [locF]; simp; omega), o5 _ (by rw [n3]; omega), low4 _ (by omega) (by rw [n3]; omega),
      o3 _ (by omega), al.low _ (by omega), low1 _ (by omega) (by omega), lowE _ (Or.inl lt)]
  have freshF : (m5.release (fr3.next.jump (if c = 0 then 2 else 1))).Fresh := (fresh4.store hs5).release _
  have nextF : N ≤ (m5.release (fr3.next.jump (if c = 0 then 2 else 1))).next := by
    rw [Mem.release_next, n5]; simp [m4]; omega
  have locL : fr.locals.set 3 mE.next = [N, N + 1, N + 2, N + 5, N + 4] := by simp [fr, List.range', nextE]
  have locF' : (fr3.next.jump (if c = 0 then 2 else 1)).locals = (fr.locals.set 3 mE.next).set 4 m3.next := rfl
  rcases confA with ⟨rfl, conf2⟩ | ⟨hb, rfl, le, blk, conf2⟩
  · -- `allocate` gave null: `allocateBytes` throws, with nothing allocated.
    have hc1 : c = 1 := by simpa [Mem.ptrCmp, Mem.ptrEq] using hc.symm
    subst hc1
    have conf5 : Confined N m5 ((fr.locals.set 3 mE.next).set 4 m3.next) :=
      (((conf2.of_alive (alive_store hs3)).live (x := 4) (by rw [locL]; rfl) _).of_alive (alive_store hs5))
    have stepT : P.run orc 2 { mem := m5, made := k2, stack := [fr3.next.jump 1], status := .running } =
        { mem := m5.release (fr3.next.jump 1), made := k2, stack := [], status := .unwind "std::bad_alloc" } := by
      rw [run_two, step_throw rfl rfl rfl]
      exact step_unwind_out rfl rfl
    have e := hrun 2
    simp only [show ((1 : Int) = 0) = False by simp, ite_false] at e lowF freshF nextF
    refine ⟨1 + n2 + 1 + 3 + 2, .unwind "std::bad_alloc", by rw [e, stepT]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [e, stepT]
    refine ⟨⟨rfl, lowF, freshF, nextF, Or.inl ⟨rfl, ?_⟩, fun h => absurd rfl h⟩, fun hn hg _ _ => granted hg hn rfl⟩
    rw [← locF'] at conf5
    simpa using conf5.release
  · -- `allocate` gave a block: `allocateBytes` returns it.
    have hc0' : c = 0 := hc0.2 (by simp)
    subst hc0'
    have lt : hb < m2.next := Nat.lt_of_not_le fun h => by
      have := al.fresh hb h; rw [blk] at this; cases this
    have conf5 : Confined N m5 (hb :: (fr.locals.set 3 mE.next).set 4 m3.next) := by
      have := (((conf2.of_alive (alive_store hs3)).live (x := 5) (by rw [locL]; rfl) _).of_alive (alive_store hs5))
      simpa using this
    have own5' : m5.Own (N + 5) := Mem.Own.of_block_eq (o5 _ (by rw [n3]; omega)) own45
    have rd5' : m5.read (.ptr (N + 5) 0 0) .ptr = some (.ptr hb 0 0) := by
      rw [read_of_block_eq (o5 _ (by rw [n3]; omega))]; exact rd45
    have stepR' : P.run orc 1 { mem := m5, made := k2, stack := [fr3.next.jump 2], status := .running } =
        { mem := m5.release (fr3.next.jump 2), made := k2, stack := [], status := .ret (some (.ptr hb 0 0)) } :=
      step_ret rfl rfl rfl (operand_var at35.next.next own5' rd5')
    have e := hrun 1
    simp only [ite_true] at e lowF freshF nextF locF
    refine ⟨1 + n2 + 1 + 3 + 1, .ret (some (.ptr hb 0 0)), by rw [e, stepR']; exact ⟨rfl, rfl⟩, ?_⟩
    rw [e, stepR']
    refine ⟨⟨⟨lowF, freshF, nextF, Or.inr ⟨hb, by omega, rfl, ?_, ?_⟩, fun _ => al.small (by simp)⟩, by simp⟩,
      fun _ _ _ e => by cases e⟩
    · rw [Mem.release_other _ _ (by rw [locF]; simp; omega), o5 _ (by rw [n3]; omega),
        low4 _ (by omega) (by rw [n3]; omega), o3 _ (by omega), blk]
    · rw [← locF'] at conf5
      exact conf5.release_but

theorem allocateBytes_correct (P : Program) (nf : P.find "malloc" = none)
    (found : P.find allocateFn_2.name = some allocateFn_2) (q : Value) (n a : Int) :
    Triple P allocateBytesFn (BytesPre q n a) (BytesPost n) :=
  (allocateBytes_oracle P nf found q n a).triple fun _ _ _ _ _ h => h.1

/-! ## The constructor `Box(Value*, Memory&)` -/

/-- `p + n` is in bounds of its block, `n` bytes being the object's. -/
def Fits (m : Mem) (p : Value) (n : Nat) : Prop := ∀ b off t, p = .ptr b off t → off + n ≤ (m.blocks b).size

/-- What the constructor needs: a fresh memory; `this`, through a tag that may write its 16 bytes; and
the value and the allocator, pointers. -/
def CtorPre (p v q : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p, v, q] ∧ m.CanWrite p ∧ Fits m p 16 ∧ MemTy.ptr.admits v = true ∧ MemTy.ptr.admits q = true

/-- It stores the value at `this` and the allocator 8 bytes after, and writes nothing else. -/
def CtorPost (p v q : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read p .ptr = some v ∧ m'.read (p.shift 8) .ptr = some q ∧ Writes m m' p 16
  | _, _ => False

theorem ptr_width : MemTy.ptr.width = 8 := rfl

theorem ctor_correct (P : Program) (p v q : Value) : Triple P BoxFn_3 (CtorPre p v q) (CtorPost p v q) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, av, aq⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := w.canRead.ptr
  have hlt : b < m.next := fresh.lt_of_canRead w.canRead
  have acc : BoxFn_3.accepts [.ptr b off t, v, q] = true := by
    simp only [Func.accepts, BoxFn_3]
    simp [av, aq]
    rfl
  let N := m.next
  let mE := (m.allocLocals BoxFn_3.locals [.ptr b off t, v, q]).1
  let fr : Frame := { func := BoxFn_3, locals := List.range' N 3 }
  have hcall : BoxFn_3.call m [.ptr b off t, v, q] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 3 := allocLocals_next _ _ _
  have lowE : ∀ b, (b < N ∨ N + 3 ≤ b) → mE.blocks b = m.blocks b := fun b h => allocLocals_other _ _ _ b h
  have e0 := allocLocals_at m BoxFn_3.locals [.ptr b off t, v, q] 0 _ rfl
  have e1 := allocLocals_at m BoxFn_3.locals [.ptr b off t, v, q] 1 _ rfl
  have e2 := allocLocals_at m BoxFn_3.locals [.ptr b off t, v, q] 2 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  obtain ⟨own1, -, rd1⟩ := param_block mE .ptr _ (N + 1) e1 (Func.accepts_admits (i := 1) acc rfl rfl)
  obtain ⟨own2, -, rd2⟩ := param_block mE .ptr _ (N + 2) e2 (Func.accepts_admits (i := 2) acc rfl rfl)
  have at0 : fr.At 0 N .ptr := ⟨by simp [fr, List.range'], rfl⟩
  have at1 : fr.At 1 (N + 1) .ptr := ⟨by simp [fr, List.range'], rfl⟩
  have at2 : fr.At 2 (N + 2) .ptr := ⟨by simp [fr, List.range'], rfl⟩
  have freshE : mE.Fresh := fresh.allocLocals _ _
  have bE : mE.blocks b = m.blocks b := lowE b (Or.inl hlt)
  have wE : mE.CanWrite (.ptr b off t) := canWrite_of_block_eq bE w
  have fitsE : off + 16 ≤ (mE.blocks b).size := by rw [bE]; exact fits b off t rfl
  have off0 : mE.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := mE) (t := t) 0 wE.alive (by omega)
  obtain ⟨m1, hs1, w1, rv1, sz1, n1, o1⟩ := store_canWrite wE (ty := .ptr) (by rw [ptr_width]; omega) av
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (operand_var at1 own1 rd1) (write_at at0 own0 rd0 off0 hs1))
  have own01 : m1.Own N := Mem.Own.of_block_eq (o1 _ (by omega)) own0
  have rd01 : m1.read (.ptr N 0 0) .ptr = some (.ptr b off t) := by rw [read_of_block_eq (o1 _ (by omega))]; exact rd0
  have own21 : m1.Own (N + 2) := Mem.Own.of_block_eq (o1 _ (by omega)) own2
  have rd21 : m1.read (.ptr (N + 2) 0 0) .ptr = some q := by rw [read_of_block_eq (o1 _ (by omega))]; exact rd2
  have off8 : m1.offset (.ptr b off t) ((8 : Nat) : Int) 1 = .ok (.ptr b (off + 8) t) :=
    offset_in 8 w1.alive (by rw [sz1]; omega)
  obtain ⟨m2, hs2, w2, rq2, sz2, n2, o2⟩ := store_canWrite (w1.move (off + 8)) (ty := .ptr) (by rw [ptr_width, sz1]; omega) aq
  have step2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m2, made := k, stack := [fr.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (operand_var at2.next own21 rd21) (write_at at0.next own01 rd01 off8 hs2))
  have step3 : P.step orc { mem := m2, made := k, stack := [fr.next.next], status := .running } =
      { mem := m2.release fr.next.next, made := k, stack := [], status := .ret none } :=
    step_ret_none rfl rfl rfl
  have hrun : P.run orc 3 (BoxFn_3.call m [.ptr b off t, v, q] k) =
      { mem := m2.release fr.next.next, made := k, stack := [], status := .ret none } := by
    rw [hcall, run_three, step1, step2, step3]
  refine ⟨3, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have rel : ∀ b', b' < N → (m2.release fr.next.next).blocks b' = m2.blocks b' :=
    fun b' lt => Mem.release_other _ _ (by simp [fr, Frame.next, List.mem_range'_1]; omega)
  have fresh2 : m2.Fresh := (freshE.store hs1).store hs2
  refine ⟨?_, ?_, ?_, canWrite_of_block_eq (rel b hlt) (w2.move off), fresh2.release _, by
    rw [Mem.release_next, n2, n1, nextE]; omega, ?_⟩
  · rw [read_of_block_eq (rel b hlt), read_store_disjoint hs2 (fun _ _ _ _ _ e e' => by
      cases e; cases e'; exact Or.inl (by rw [ptr_width]; omega))]
    exact rv1
  · rw [Value.shift, read_of_block_eq (rel b hlt)]; exact rq2
  · exact (((Keeps.of_blocks fun b' lt => lowE b' (Or.inl lt)).trans (Keeps.of_store hs1
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by rw [ptr_width]; omega⟩)
      ⟨_, _, _, rfl⟩)).trans (Keeps.of_store hs2
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [ptr_width]; omega⟩)
      ⟨_, _, _, rfl⟩)).trans (Keeps.of_blocks rel)
  · refine Confined.release (Confined.of_fresh fresh2 fun b' le lt => ?_)
    rw [n2, n1, nextE] at lt
    simp [fr, Frame.next, List.mem_range'_1]
    omega

/-! ## The representation -/

/-- Heap block `hb` holds the `int` `y` alone: alive, from the heap, of 4 bytes, reached only through
its root, as `malloc` gave it. -/
structure HeapInt (m : Mem) (hb : Nat) (y : Int) : Prop where
  own : m.Own hb
  heap : (m.blocks hb).kind = .heap
  size : (m.blocks hb).size = 4
  value : m.read (.ptr hb 0 0) i32 = some (.int y)

/-- `p` designates a `ds::Box<int, SystemAllocator>` whose model is `b`, holding `x`. `value_`, at `p`,
is null when `x` is none, else the start of a heap block that holds the `int`; `memory_`, at `p + 8`,
a pointer; `p` is the root of a live block, the caller's, with the object's 16 bytes in it. -/
structure BoxAt (m : Mem) (p : Value) (b : TbcDs.BoxM Int) (x : Option Int) : Prop where
  rep : b.Rep x
  root : ∃ pb off n, p = .ptr pb off 0 ∧ m.Root pb n ∧ off + 16 ≤ n
  memory : ∃ q, m.read (p.shift 8) .ptr = some q ∧ MemTy.ptr.admits q = true
  value : ∀ y, x = some y → ∃ hb, m.read p .ptr = some (.ptr hb 0 0) ∧ HeapInt m hb y
  empty : x = none → m.read p .ptr = some .null

/-- A call's `Keeps` for an object from `N` on says the same of any other, below `N`. -/
theorem Keeps.away {N : Nat} {m m' : Mem} {p p' : Value} {n n' : Nat} (h : Keeps N m m' p n)
    (hp : ∀ pb off t, p = .ptr pb off t → N ≤ pb) : Keeps N m m' p' n' := by
  refine ⟨fun b off t ty lt _ => h.read b off t ty lt ?_, fun b off t lt _ c => h.can b off t lt ?_ c,
    h.root, h.own, h.dead, h.kind⟩
  · intro pb poff pt e
    exact Or.inl (by have := hp pb poff pt e; omega)
  · intro pb poff pt e
    have := hp pb poff pt e; omega

/-- A root keeps its block able to be written through it. -/
theorem Mem.Root.canWrite {m : Mem} {b n : Nat} (h : m.Root b n) (off : Nat) : m.CanWrite (.ptr b off 0) :=
  ⟨b, off, 0, rfl, h.1, Or.inr h.2.2, Or.inr h.2.2⟩

/-- A fresh heap block of 4 bytes, reached only through its root. -/
theorem fresh_heap {m : Mem} {hb : Nat} (h : m.blocks hb = Blk.fresh .heap 4) :
    m.Own hb ∧ (m.blocks hb).kind = .heap ∧ (m.blocks hb).size = 4 ∧ m.CanWrite (.ptr hb 0 0) := by
  refine ⟨⟨by rw [h]; rfl, by rw [h]; rfl⟩, by rw [h]; rfl, by rw [h]; rfl, ⟨hb, 0, 0, rfl, by rw [h]; rfl, ?_, ?_⟩⟩ <;>
    (rw [h]; exact Or.inr rfl)

/-! ## `makeBox<int, SystemAllocator, int>` -/

/-- What `makeBox(memory, value)` needs: a fresh memory; the result's place, the root of a block of the
caller with 16 bytes there; any allocator pointer; and the argument designating `y`, an `int`, in
another block than the result's: Clang marks the result's pointer `sret noalias`, so a call whose
argument lies in the result's object is undefined there. -/
def MakePre (r q z : Value) (y : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, q, z] ∧ (∃ rb off n, r = .ptr rb off 0 ∧ m.Root rb n ∧ off + 16 ≤ n) ∧
    MemTy.ptr.admits q = true ∧ m.read z i32 = some (.int y) ∧ i32.admits (.int y) = true ∧ m.CanRead z ∧
    TbcHeap.Lowered.OptionInt.Disjoint r z

/-- On `malloc`'s success: the result is a `Box` modeled by what `BoxM.make y` gives, its value in a
fresh heap block of 4 bytes holding `y`, the only block from `m.next` on alive, with `memory` as its
allocator; the rest of memory is as it was but for the result's 16 bytes. On `malloc`'s null:
`std::bad_alloc` unwinds out of it, every block below `m.next` as it was but for the result's 16
bytes, of which it says nothing, as their pointer is `dead_on_unwind`, and none from there alive, so
nothing leaks. It never traps. `TbcDs`'s `BoxM.make` does not fail: the allocation's failure is
this theorem's alone. -/
def MakePost (r q : Value) (y : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ bx hb, TbcDs.BoxM.make y = .ok bx ∧ BoxAt m' r bx (some y) ∧
      m'.read r .ptr = some (.ptr hb 0 0) ∧ m'.read (r.shift 8) .ptr = some q ∧ m.next ≤ hb ∧
      Keeps m.next m m' r 16 ∧ m'.Fresh ∧ ∀ b, m.next ≤ b → b ≠ hb → (m'.blocks b).alive = false
  | .unwind e, m' => e = "std::bad_alloc" ∧ Keeps m.next m m' r 16 ∧ m'.Fresh ∧ m'.DeadFrom m.next
  | _, _ => False

/-- `makeBox`'s triple, and under an oracle that `Grants` it does not throw: it asks `malloc` for 4 bytes. -/
theorem makeBox_oracle (P : Program) (nf : P.find "malloc" = none)
    (found_a : P.find allocateFn_2.name = some allocateFn_2)
    (found_b : P.find allocateBytesFn.name = some allocateBytesFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (found_k : P.find BoxFn_3.name = some BoxFn_3) (r q z : Value) (y : Int) :
    TripleO P makeBoxFn (MakePre r q z y) (fun o m vs res m' => MakePost r q y m vs res m' ∧ Granted o res) := by
  intro orc m vs k ⟨fresh, hvs, ⟨rb, roff, rn, hr, root, rfits⟩, aq, hz, ay, cz, _⟩
  subst hvs hr
  obtain ⟨zb, zoff, zt, rfl⟩ := cz.ptr
  have zlt : zb < m.next := fresh.lt_of_canRead cz
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead roff)
  have acc : makeBoxFn.accepts [.ptr rb roff 0, q, .ptr zb zoff zt] = true := by
    simp only [Func.accepts, makeBoxFn]
    simp [aq]
    exact ⟨rfl, rfl⟩
  let N := m.next
  let mE := (m.allocLocals makeBoxFn.locals [.ptr rb roff 0, q, .ptr zb zoff zt]).1
  let fr : Frame := { func := makeBoxFn, locals := List.range' N 5 }
  have hcall : makeBoxFn.call m [.ptr rb roff 0, q, .ptr zb zoff zt] k =
      { mem := mE, made := k, stack := [fr], status := .running } := call_of_accepts k acc
  have nextE : mE.next = N + 5 := allocLocals_next _ _ _
  have lowE : ∀ b, (b < N ∨ N + 5 ≤ b) → mE.blocks b = m.blocks b := fun b h => allocLocals_other _ _ _ b h
  have e0 := allocLocals_at m makeBoxFn.locals [.ptr rb roff 0, q, .ptr zb zoff zt] 0 _ rfl
  have e1 := allocLocals_at m makeBoxFn.locals [.ptr rb roff 0, q, .ptr zb zoff zt] 1 _ rfl
  have e2 := allocLocals_at m makeBoxFn.locals [.ptr rb roff 0, q, .ptr zb zoff zt] 2 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  obtain ⟨own1, -, rd1⟩ := param_block mE .ptr _ (N + 1) e1 (Func.accepts_admits (i := 1) acc rfl rfl)
  obtain ⟨own2, -, rd2⟩ := param_block mE .ptr _ (N + 2) e2
  have freshE : mE.Fresh := fresh.allocLocals _ _
  have confE : Confined N mE fr.locals :=
    Confined.of_fresh freshE fun b le lt => by rw [nextE] at lt; simp only [fr, List.mem_range'_1]; omega
  -- `live 3`, `live 4`.
  let m1 := (mE.endBlock (N + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 3 mE.next }.next
  let m2 := (m1.endBlock (N + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 4 m1.next }.next
  have next1 : m1.next = N + 6 := by simp [m1, nextE]
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr1], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by simp [fr, List.range']) rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr2], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by simp [fr1, fr, List.range', Frame.next]) rfl)
  have low2 : ∀ b, b < N + 3 → m2.blocks b = mE.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp [next1]; omega), Mem.endBlock_other _ (by omega),
      Mem.alloc_other _ _ (by simp [nextE]; omega), Mem.endBlock_other _ (by omega)]
  have locs2 : fr2.locals = [N, N + 1, N + 2, N + 5, N + 6] := by
    simp [fr2, fr1, fr, List.range', Frame.next, nextE, next1]
  have at21 : fr2.At 1 (N + 1) .ptr := ⟨by rw [locs2]; rfl, rfl⟩
  have own21 : m2.Own (N + 1) := Mem.Own.of_block_eq (low2 _ (by omega)) own1
  have rd21 : m2.read (.ptr (N + 1) 0 0) .ptr = some q := by rw [read_of_block_eq (low2 _ (by omega))]; exact rd1
  have eval2 : m2.operands fr2 [.copy (.var 1), .const 4, .const 4] = .ok (m2, [q, .int 4, .int 4]) := by
    simp only [Mem.operands, operand_var at21 own21 rd21, operand_const, Res.ok_bind, Res.pure_eq]
  have fresh2 : m2.Fresh := (((freshE.endBlock _).alloc _).endBlock _).alloc _
  have conf2 : Confined N m2 fr2.locals := by
    have c1 : Confined N m1 (fr.locals.set 3 mE.next) := confE.live (by simp [fr, List.range']) _
    exact c1.live (x := 4) (by simp [fr, List.range']) _
  have next2 : m2.next = N + 7 := by simp [m2, next1]
  -- `allocateBytes(memory, 4, 4)`.
  obtain ⟨n3, r3, m3, ⟨hpost3, gr3⟩, hafter3⟩ :=
    call_rule_oracle (o := orc) (s := { mem := m2, made := k, stack := [fr2], status := .running })
      (allocateBytes_oracle P nf found_a q 4 4) rfl rfl rfl eval2 found_b ⟨fresh2, rfl, aq, by decide, by decide, by decide, by decide⟩
  have lowM : ∀ b, b < N → m2.blocks b = m.blocks b := fun b lt => by rw [low2 _ (by omega), lowE _ (Or.inl lt)]
  have hrun0 : ∀ j, P.run orc (2 + j) (makeBoxFn.call m [.ptr rb roff 0, q, .ptr zb zoff zt] k) =
      P.run orc j { mem := m2, made := k, stack := [fr2], status := .running } := by
    intro j; rw [hcall, run_add, run_two, step1, step2]
  cases r3 with
  | trap => exact hpost3.elim
  | unwind e =>
    -- `malloc` gave null: the exception unwinds out of `makeBox`, which ends its locals.
    obtain ⟨rfl, al⟩ := hpost3
    have hs : P.run orc n3 { mem := m2, made := k, stack := [fr2], status := .running } =
        { mem := m3.release fr2, made := (P.run orc n3 { mem := m2, made := k, stack := [fr2], status := .running }).made,
          stack := [], status := .unwind "std::bad_alloc" } := by
      rw [hafter3]; simp [State.unwindInto, fr2, fr1, fr, Frame.next, makeBoxFn]
    refine ⟨2 + n3, .unwind "std::bad_alloc", by rw [hrun0, hs]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun0, hs]
    have conf3 : Confined N m3 fr2.locals := by
      rcases al.confined conf2 with ⟨-, c⟩ | ⟨hb, e, -⟩
      · exact c
      · cases e
    refine ⟨⟨rfl, Keeps.of_blocks fun b lt => ?_, al.fresh.release _, conf3.release⟩, gr3 (by decide)⟩
    rw [Mem.release_other _ _ (by rw [locs2]; simp; omega), al.low _ (by omega), lowM b lt]
  | ret rv =>
  cases rv with
  | none => exact hpost3.elim
  | some v =>
  obtain ⟨al, vnn⟩ := hpost3
  generalize hs3 : P.run orc n3 { mem := m2, made := k, stack := [fr2], status := .running } = s3 at hafter3
  obtain ⟨sm3, k3, sstack3, sstatus3⟩ := s3
  obtain ⟨hm3, rfl, rfl⟩ := hafter3
  simp only at hm3
  subst sm3
  obtain ⟨hb, hble, rfl, blk, dead3⟩ : ∃ hb, m2.next ≤ hb ∧ v = .ptr hb 0 0 ∧ m3.blocks hb = Blk.fresh .heap 4 ∧
      Confined N m3 (hb :: fr2.locals) := by
    rcases al.confined conf2 with ⟨e, -⟩ | ⟨hb, e, le, blk, c⟩
    · exact absurd e vnn
    · exact ⟨hb, le, e, blk, c⟩
  have hbN : N + 7 ≤ hb := next2 ▸ hble
  have hblt : hb < m3.next := Nat.lt_of_not_le fun h => by
    have := al.fresh hb h; rw [blk] at this; cases this
  -- The value goes to the temporary, then to `value`.
  have low3 : ∀ b, b < N + 7 → m3.blocks b = m2.blocks b := fun b lt => al.low b (by omega)
  have own36 : m3.Own (N + 6) := by
    refine Mem.Own.of_block_eq (low3 _ (by omega)) ?_
    have := Mem.own_alloc_fresh (m1.endBlock (N + 4)) .«local» MemTy.ptr.width; simpa [next1] using this
  obtain ⟨m4, hs4, own46, rd46, -, n4, o4⟩ :=
    store_own (off := 0) (ty := .ptr) (v := .ptr hb 0 0) own36 (by
      rw [low3 _ (by omega)]
      show 0 + 8 ≤ (((m1.endBlock (N + 4)).alloc _).blocks (N + 6)).size
      rw [show N + 6 = (m1.endBlock (N + 4)).next by simp [next1], size_fresh]
      exact Nat.le_refl _) rfl
  have at24 : fr2.At 4 (N + 6) .ptr := ⟨by rw [locs2]; rfl, rfl⟩
  have stepR3 : P.step orc { mem := m3, made := k3, stack := [fr2], status := .ret (some (.ptr hb 0 0)) } =
      { mem := m4, made := k3, stack := [fr2.next], status := .running } :=
    step_resume_some rfl (write_var at24 hs4)
  have b25 : m2.blocks (N + 5) = m1.blocks (N + 5) := by
    rw [Mem.alloc_other _ _ (by simp [next1]), Mem.endBlock_other _ (by omega)]
  have own15 : m1.Own (N + 5) := by
    have := Mem.own_alloc_fresh (mE.endBlock (N + 3)) .«local» MemTy.ptr.width; simpa [nextE] using this
  have b45 : m4.blocks (N + 5) = m1.blocks (N + 5) := by rw [o4 _ (by omega), low3 _ (by omega), b25]
  have own45 : m4.Own (N + 5) := Mem.Own.of_block_eq b45 own15
  have size45 : (m4.blocks (N + 5)).size = 8 := by
    rw [b45]
    show (((mE.endBlock (N + 3)).alloc _).blocks (N + 5)).size = 8
    rw [show N + 5 = (mE.endBlock (N + 3)).next by simp [nextE], size_fresh]
    rfl
  obtain ⟨m5, hs5, own55, rd55, -, n5, o5⟩ :=
    store_own (off := 0) (ty := .ptr) (v := .ptr hb 0 0) own45 (by rw [size45]; simp [MemTy.width]) rfl
  have at23 : fr2.next.At 3 (N + 5) .ptr := ⟨by rw [show fr2.next.locals = fr2.locals from rfl, locs2]; rfl, rfl⟩
  have stepA : P.step orc { mem := m4, made := k3, stack := [fr2.next], status := .running } =
      { mem := m5, made := k3, stack := [fr2.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (operand_var at24.next own46 rd46) (write_var at23 hs5))
  have stepG : P.step orc { mem := m5, made := k3, stack := [fr2.next.next], status := .running } =
      { mem := m5, made := k3, stack := [fr2.next.next.jump 1], status := .running } :=
    step_goto rfl rfl rfl
  -- `std::construct_at(value, std::forward<int>(arguments))`.
  let fr6 := fr2.next.next.jump 1
  have locs6 : fr6.locals = [N, N + 1, N + 2, N + 5, N + 6] := locs2
  have low5 : ∀ b, b ≠ N + 5 → b ≠ N + 6 → m5.blocks b = m3.blocks b := fun b n5' n6 => (o5 b n5').trans (o4 b n6)
  have lowB : ∀ b, b < N → m5.blocks b = m.blocks b := fun b lt => by
    rw [low5 _ (by omega) (by omega), low3 _ (by omega), lowM b lt]
  have own52 : m5.Own (N + 2) := Mem.Own.of_block_eq ((low5 _ (by omega) (by omega)).trans (low3 _ (by omega))) (Mem.Own.of_block_eq (low2 _ (by omega)) own2)
  have rd52 : m5.read (.ptr (N + 2) 0 0) .ptr = some (.ptr zb zoff zt) := by
    rw [read_of_block_eq ((low5 _ (by omega) (by omega)).trans ((low3 _ (by omega)).trans (low2 _ (by omega))))]; exact rd2
  have at63 : fr6.At 3 (N + 5) .ptr := ⟨by rw [locs6]; rfl, rfl⟩
  have at62 : fr6.At 2 (N + 2) .ptr := ⟨by rw [locs6]; rfl, rfl⟩
  have eval6 : m5.operands fr6 [.copy (.var 3), .copy (.var 2)] = .ok (m5, [.ptr hb 0 0, .ptr zb zoff zt]) := by
    simp only [Mem.operands, operand_var at63 own55 rd55, operand_var at62 own52 rd52, Res.ok_bind, Res.pure_eq]
  have hb5 : m5.blocks hb = Blk.fresh .heap 4 := by rw [low5 _ (by omega) (by omega), blk]
  obtain ⟨ownH, kindH, sizeH, wH⟩ := fresh_heap hb5
  have fresh5 : m5.Fresh := (al.fresh.store hs4).store hs5
  have next5 : m5.next = m3.next := by rw [n5, n4]
  have preC : TbcHeap.Lowered.OptionInt.ConstructPre (.ptr hb 0 0) (.ptr zb zoff zt) y m5 [.ptr hb 0 0, .ptr zb zoff zt] :=
    ⟨fresh5, rfl, wH, fun _ _ _ e => by cases e; rw [sizeH]; omega, by rw [read_of_block_eq (lowB zb zlt)]; exact hz, ay,
      canRead_of_block_eq (lowB zb zlt) cz, fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega⟩
  obtain ⟨n6, r6, m6, hpost6, hafter6⟩ :=
    call_rule (o := orc) (s := { mem := m5, made := k3, stack := [fr6], status := .running })
      (TbcHeap.Lowered.OptionInt.construct_at_correct P (.ptr hb 0 0) (.ptr zb zoff zt) y) rfl rfl rfl eval6 found_c preC
  cases r6 with
  | trap => exact hpost6.elim
  | unwind e => exact hpost6.elim
  | ret rv6 =>
  obtain ⟨rfl, hy6, wr6⟩ := hpost6
  generalize hs6 : P.run orc n6 { mem := m5, made := k3, stack := [fr6], status := .running } = s6 at hafter6
  obtain ⟨sm6, k6, sstack6, sstatus6⟩ := s6
  obtain ⟨hm6, rfl, rfl⟩ := hafter6
  simp only at hm6
  subst sm6
  have stepR6 : P.step orc { mem := m6, made := k6, stack := [fr6], status := .ret (some (.ptr hb 0 0)) } =
      { mem := m6, made := k6, stack := [fr6.next], status := .running } := step_resume rfl
  have stepG6 : P.step orc { mem := m6, made := k6, stack := [fr6.next], status := .running } =
      { mem := m6, made := k6, stack := [fr6.next.jump 3], status := .running } := step_goto rfl rfl rfl
  -- `Box<int, SystemAllocator>{value, memory}` at the result's place.
  let fr7 := fr6.next.jump 3
  have locs7 : fr7.locals = [N, N + 1, N + 2, N + 5, N + 6] := locs2
  have k6' := wr6.keeps
  have own60 : m6.Own N := k6'.own _ (by omega) (Mem.Own.of_block_eq ((low5 _ (by omega) (by omega)).trans
    ((low3 _ (by omega)).trans (low2 _ (by omega)))) own0)
  have rd60 : m6.read (.ptr N 0 0) .ptr = some (.ptr rb roff 0) := by
    rw [k6'.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
      read_of_block_eq ((low5 _ (by omega) (by omega)).trans ((low3 _ (by omega)).trans (low2 _ (by omega))))]
    exact rd0
  have own65 : m6.Own (N + 5) := k6'.own _ (by omega) own55
  have rd65 : m6.read (.ptr (N + 5) 0 0) .ptr = some (.ptr hb 0 0) := by
    rw [k6'.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega))]; exact rd55
  have own61 : m6.Own (N + 1) := k6'.own _ (by omega) (Mem.Own.of_block_eq ((low5 _ (by omega) (by omega)).trans
    (low3 _ (by omega))) own21)
  have rd61 : m6.read (.ptr (N + 1) 0 0) .ptr = some q := by
    rw [k6'.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
      read_of_block_eq ((low5 _ (by omega) (by omega)).trans (low3 _ (by omega)))]
    exact rd21
  have at70 : fr7.At 0 N .ptr := ⟨by rw [locs7]; rfl, rfl⟩
  have at73 : fr7.At 3 (N + 5) .ptr := ⟨by rw [locs7]; rfl, rfl⟩
  have at71 : fr7.At 1 (N + 1) .ptr := ⟨by rw [locs7]; rfl, rfl⟩
  have eval7 : m6.operands fr7 [.copy (.var 0), .copy (.var 3), .copy (.var 1)] =
      .ok (m6, [.ptr rb roff 0, .ptr hb 0 0, q]) := by
    simp only [Mem.operands, operand_var at70 own60 rd60, operand_var at73 own65 rd65, operand_var at71 own61 rd61,
      Res.ok_bind, Res.pure_eq]
  have root6 : m6.Root rb rn := k6'.root _ _ (by omega) (Mem.Root.of_block_eq (lowB rb rlt) root)
  have preK : CtorPre (.ptr rb roff 0) (.ptr hb 0 0) q m6 [.ptr rb roff 0, .ptr hb 0 0, q] :=
    ⟨wr6.fresh, rfl, Mem.Root.canWrite root6 roff, fun _ _ _ e => by cases e; rw [root6.2.1]; exact rfits, rfl, aq⟩
  obtain ⟨n7, r7, m7, hpost7, hafter7⟩ :=
    call_rule (o := orc) (s := { mem := m6, made := k6, stack := [fr7], status := .running })
      (ctor_correct P (.ptr rb roff 0) (.ptr hb 0 0) q) rfl rfl rfl eval7 found_k preK
  cases r7 with
  | trap => exact hpost7.elim
  | unwind e => exact hpost7.elim
  | ret rv7 =>
  cases rv7 with
  | some _ => exact hpost7.elim
  | none =>
  obtain ⟨rv7, rq7, wr7⟩ := hpost7
  generalize hs7 : P.run orc n7 { mem := m6, made := k6, stack := [fr7], status := .running } = s7 at hafter7
  obtain ⟨sm7, k7, sstack7, sstatus7⟩ := s7
  obtain ⟨hm7, rfl, rfl⟩ := hafter7
  simp only at hm7
  subst sm7
  have stepR7 : P.step orc { mem := m7, made := k7, stack := [fr7], status := .ret none } =
      { mem := m7, made := k7, stack := [fr7.next], status := .running } := step_resume rfl
  have stepE : P.step orc { mem := m7, made := k7, stack := [fr7.next], status := .running } =
      { mem := m7.release fr7.next, made := k7, stack := [], status := .ret none } := step_ret_none rfl rfl rfl
  have hrun : P.run orc (2 + (n3 + (3 + (n6 + (2 + (n7 + 2)))))) (makeBoxFn.call m [.ptr rb roff 0, q, .ptr zb zoff zt] k) =
      { mem := m7.release fr7.next, made := k7, stack := [], status := .ret none } := by
    rw [hrun0, run_add, hs3, run_add, run_three, stepR3, stepA, stepG, run_add, hs6, run_add, run_two, stepR6, stepG6,
      run_add, hs7, run_two, stepR7, stepE]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  -- The result.
  have relF : ∀ b, b ∉ [N, N + 1, N + 2, N + 5, N + 6] → (m7.release fr7.next).blocks b = m7.blocks b :=
    fun b h => Mem.release_other _ _ (by rw [show fr7.next.locals = fr7.locals from rfl, locs7]; exact h)
  have nhb : hb ∉ [N, N + 1, N + 2, N + 5, N + 6] := by simp; omega
  have nrb : rb ∉ [N, N + 1, N + 2, N + 5, N + 6] := by simp; omega
  have k7' := wr7.keeps
  have lt5 : hb < m5.next := by rw [next5]; exact hblt
  have rootH : m7.Root hb 4 :=
    k7'.root _ _ (by have := wr6.next; omega) (k6'.root _ _ lt5 (by rw [← sizeH]; exact ownH.root))
  have heapF : HeapInt (m7.release fr7.next) hb y := by
    refine ⟨Mem.Own.of_block_eq (relF hb nhb) (k7'.own _ (by have := wr6.next; omega) (k6'.own _ lt5 ownH)),
      by rw [relF hb nhb, k7'.kind _ (by have := wr6.next; omega), k6'.kind _ lt5, kindH],
      by rw [relF hb nhb]; exact rootH.2.1, ?_⟩
    rw [read_of_block_eq (relF hb nhb), k7'.read _ _ _ _ (by have := wr6.next; omega)
      (fun _ _ _ e => by cases e; exact Or.inl (by omega))]
    exact hy6
  have rdF : (m7.release fr7.next).read (.ptr rb roff 0) .ptr = some (.ptr hb 0 0) := by
    rw [read_of_block_eq (relF rb nrb)]; exact rv7
  refine ⟨⟨{ value := some (some y) }, hb, rfl, ⟨rfl, ⟨rb, roff, rn, rfl, ?_, rfits⟩, ⟨q, ?_, aq⟩,
    fun y' e => by cases e; exact ⟨hb, rdF, heapF⟩, fun e => by cases e⟩, rdF, ?_, by omega, ?_, ?_, ?_⟩,
    fun _ _ e => by cases e⟩
  · exact Mem.Root.of_block_eq (relF rb nrb) (k7'.root _ _ (by have := wr6.next; omega) root6)
  · rw [Value.shift, read_of_block_eq (relF rb nrb)]; exact rq7
  · rw [Value.shift, read_of_block_eq (relF rb nrb)]; exact rq7
  · exact ((((Keeps.of_blocks lowB).trans (Keeps.away (k6'.mono (show N ≤ m5.next by omega))
      (fun _ _ _ e => by cases e; omega))).trans
      (k7'.mono (by have := wr6.next; omega))).trans (Keeps.of_blocks fun b lt => relF b (by simp; omega)))
  · exact wr7.fresh.release _
  · have c5 : Confined N m5 (hb :: fr2.locals) := (dead3.of_alive (alive_store hs4)).of_alive (alive_store hs5)
    have c6 : Confined N m6 (hb :: fr2.locals) := c5.call wr6.keeps wr6.dead
    have c7 : Confined N m7 (hb :: fr2.locals) := c6.call wr7.keeps wr7.dead
    exact c7.release_but (fr := fr7.next)

theorem makeBox_correct (P : Program) (nf : P.find "malloc" = none)
    (found_a : P.find allocateFn_2.name = some allocateFn_2)
    (found_b : P.find allocateBytesFn.name = some allocateBytesFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (found_k : P.find BoxFn_3.name = some BoxFn_3) (r q z : Value) (y : Int) :
    Triple P makeBoxFn (MakePre r q z y) (MakePost r q y) :=
  (makeBox_oracle P nf found_a found_b found_c found_k r q z y).triple fun _ _ _ _ _ h => h.1

/-! ## `get` -/

/-- What `get` needs: a fresh memory, and `this`, its one argument, designating a `Box` whose model
is `bx`, holding `x`. -/
def GetPre (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p] ∧ BoxAt m p bx x

/-- On a return, `BoxM.get` gives `y`, and the result is the start of the heap block, through which a
load of `int` reads `y`; on a trap, `BoxM.get` traps. Either way `get` has only read `this`'s block,
and on a return its locals are dead again. It never throws. -/
def GetPost (p : Value) (bx : TbcDs.BoxM Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => ∃ y hb, bx.get = .ok y ∧ v = some (.ptr hb 0 0) ∧ m'.read (.ptr hb 0 0) i32 = some (.int y) ∧
      ReadOnly m m' p ∧ m'.DeadFrom m.next
  | .trap, m' => bx.get = .trap ∧ ReadOnly m m' p
  | .unwind _, _ => False

/-- What `value_` reads: null in an empty `Box`, else the start of a heap block holding the value. -/
theorem BoxAt.value_read {m : Mem} {p : Value} {bx : TbcDs.BoxM Int} {x : Option Int} (h : BoxAt m p bx x) :
    ∃ v, m.read p .ptr = some v ∧ (x = none → v = .null) ∧
      ∀ y, x = some y → ∃ hb, v = .ptr hb 0 0 ∧ HeapInt m hb y := by
  cases x with
  | none => exact ⟨.null, h.empty rfl, fun _ => rfl, fun _ e => by cases e⟩
  | some y =>
    obtain ⟨hb, rd, hi⟩ := h.value y rfl
    refine ⟨.ptr hb 0 0, rd, (fun e => by cases e), ?_⟩
    intro y' e
    cases e
    exact ⟨hb, rfl, hi⟩

theorem get_correct (P : Program) (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P getFn_2 (GetPre p bx x) (GetPost p bx) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨pb, off, n, hp, root, fits⟩ := h.root
  subst hp
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : getFn_2.accepts [.ptr pb off 0] = true := rfl
  let N := m.next
  let mE := (m.allocLocals getFn_2.locals [.ptr pb off 0]).1
  let fr : Frame := { func := getFn_2, locals := List.range' N 3 }
  have hcall : getFn_2.call m [.ptr pb off 0] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 3 := allocLocals_next _ _ _
  have lowE : ∀ b, (b < N ∨ N + 3 ≤ b) → mE.blocks b = m.blocks b := fun b h => allocLocals_other _ _ _ b h
  have e0 := allocLocals_at m getFn_2.locals [.ptr pb off 0] 0 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  have freshE : mE.Fresh := fresh.allocLocals _ _
  -- `live 1`, and `value_ != nullptr` into it.
  let m1 := (mE.endBlock (N + 1)).alloc (Blk.fresh .«local» bool.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr1], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val bool) (by simp [fr, List.range']) rfl)
  have low1 : ∀ b, b < N → m1.blocks b = m.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp [nextE]; omega), Mem.endBlock_other _ (by omega), lowE _ (Or.inl lt)]
  have own10 : m1.Own N := Mem.Own.of_block_eq (by rw [Mem.alloc_other _ _ (by simp [nextE]), Mem.endBlock_other _ (by omega)]) own0
  have rd10 : m1.read (.ptr N 0 0) .ptr = some (.ptr pb off 0) := by
    rw [read_of_block_eq (b := N) (m := mE) (by rw [Mem.alloc_other _ _ (by simp [nextE]), Mem.endBlock_other _ (by omega)])]
    exact rd0
  have at10 : fr1.At 0 N .ptr := ⟨by simp [fr1, fr, List.range', Frame.next], rfl⟩
  have at11 : fr1.At 1 (N + 3) bool := ⟨by simp [fr1, fr, List.range', Frame.next, nextE], rfl⟩
  have own13 : m1.Own (N + 3) := by have := Mem.own_alloc_fresh (mE.endBlock (N + 1)) .«local» bool.width; simpa [nextE] using this
  have size13 : (m1.blocks (N + 3)).size = 1 := by
    show (((mE.endBlock (N + 1)).alloc _).blocks (N + 3)).size = 1
    rw [show N + 3 = (mE.endBlock (N + 1)).next by simp [nextE], size_fresh]; rfl
  obtain ⟨v0, rv0, vnone, vsome⟩ := h.value_read
  have rv01 : m1.read (.ptr pb (off + 0) 0) .ptr = some v0 := by rw [Nat.add_zero, read_of_block_eq (low1 pb plt)]; exact rv0
  have can1 : m1.CanRead (.ptr pb off 0) := canRead_of_block_eq (low1 pb plt) (root.canRead off)
  obtain ⟨m1', op1, hl1, r1', n1', c1', o1'⟩ := operand_field at10 own10 rd10 can1 rv01
  have cmp : ∃ c : Int, m1'.ptrCmp .ne v0 .null = .ok c ∧ (x = none → c = 0) ∧ (∀ y, x = some y → c = 1) := by
    cases x with
    | none => rw [vnone rfl]; exact ⟨0, rfl, fun _ => rfl, fun _ e => by cases e⟩
    | some y =>
      obtain ⟨hb, rfl, hi⟩ := vsome y rfl
      have hlt : hb < m.next := Nat.lt_of_not_le fun le => by have := fresh hb le; rw [hi.own.1] at this; cases this
      have al : (m1'.blocks hb).alive = true := by
        by_cases e : hb = pb
        · subst e; exact (Mem.read_bounds (r1' ▸ rv01)).1
        · rw [o1' _ e, low1 _ hlt]; exact hi.own.1
      exact ⟨1, by simp [Mem.ptrCmp, ptrEq_ptr_null al], (fun e => by cases e), fun _ _ => rfl⟩
  obtain ⟨c, hc, cnone, csome⟩ := cmp
  have own13' : m1'.Own (N + 3) := Mem.Own.of_block_eq (o1' _ (by omega)) own13
  obtain ⟨m2, hs2, own23, rd23, -, n2, o2⟩ := store_own (off := 0) (ty := bool) (v := .int c) own13'
    (by rw [o1' _ (by omega), size13]; simp [MemTy.width]) (by
      cases x with
      | none => rw [cnone rfl]; rfl
      | some y => rw [csome y rfl]; rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (by
      simp only [Mem.rvalue, op1, Res.ok_bind, operand_null, hc, Res.pure_eq]) (write_var at11 hs2))
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr1.next.jump (if c = 0 then 1 else 2)], status := .running } :=
    step_branch rfl rfl rfl (int_var at11.next own23 rd23)
  have hrun : ∀ j, P.run orc (3 + j) (getFn_2.call m [.ptr pb off 0] k) =
      P.run orc j { mem := m2, made := k, stack := [fr1.next.jump (if c = 0 then 1 else 2)], status := .running } := by
    intro j; rw [hcall, run_add, run_three, step1, step2, step3]
  -- Up to `m2`, `get` has only read `this`'s block.
  have low2 : ∀ b, b < N → b ≠ pb → m2.blocks b = m.blocks b := fun b lt ne => by
    rw [o2 _ (by omega), o1' _ ne, low1 _ lt]
  have read2 : ∀ b off' t ty, b < N → m2.read (.ptr b off' t) ty = m.read (.ptr b off' t) ty := by
    intro b off' t ty lt
    rw [read_of_block_eq (b := b) (m := m1') (o2 _ (by omega)), r1', read_of_block_eq (low1 b lt)]
  have can2 : ∀ q, m.CanRead q → m2.CanRead q := by
    intro q hq
    obtain ⟨b, off', t, rfl⟩ := hq.ptr
    have lt := fresh.lt_of_canRead hq
    exact canRead_of_block_eq (o2 _ (by omega)) (c1' _ (canRead_of_block_eq (low1 b lt) hq))
  have fresh2 : m2.Fresh := (((freshE.endBlock _).alloc _).load hl1).store hs2
  have conf2 : Confined N m2 (fr.locals.set 1 mE.next) :=
    (((Confined.of_fresh freshE fun b le lt => by
      rw [nextE] at lt; simp only [fr, List.mem_range'_1]; omega : Confined N mE fr.locals).live (x := 1)
      (by simp [fr, List.range']) _).of_alive (alive_load hl1)).of_alive (alive_store hs2)
  cases x with
  | none =>
    have c0 := cnone rfl
    subst c0
    have hrunT : P.run orc 4 (getFn_2.call m [.ptr pb off 0] k) =
        { mem := m2, made := k, stack := [fr1.next.jump 1], status := .trap } := by
      rw [show 4 = 3 + 1 from rfl, hrun, show (if (0 : Int) = 0 then (1 : Nat) else 2) = 1 from rfl, run_one]
      exact step_trap rfl rfl rfl
    refine ⟨4, .trap, by rw [hrunT]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hrunT]
    exact ⟨(TbcDs.BoxM.get_rep h.rep).2 rfl, ⟨read2, can2, fun _ _ _ e b lt ne => by cases e; exact low2 b lt ne, fresh2⟩⟩
  | some y =>
    have c1 := csome y rfl
    subst c1
    obtain ⟨hb, rfl, hi⟩ := vsome y rfl
    have hlt : hb < N := Nat.lt_of_not_le fun le => by have := fresh hb le; rw [hi.own.1] at this; cases this
    have hbpb : hb ≠ pb := fun e => by
      subst e; have := hi.size; rw [root.2.1] at this; omega
    -- `live 2`, `value_` into it, returned.
    let fr2 := fr1.next.jump 2
    let m3 := (m2.endBlock (N + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
    have next2 : m2.next = N + 4 := by rw [n2, n1']; simp [m1, nextE]
    have stepL : P.step orc { mem := m2, made := k, stack := [fr2], status := .running } =
        { mem := m3, made := k, stack := [fr3], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by simp [fr2, fr1, fr, List.range', Frame.next, Frame.jump]) rfl)
    have low3 : ∀ b, b ≠ N + 2 → b ≠ N + 4 → m3.blocks b = m2.blocks b := fun b n2' n4 => by
      rw [Mem.alloc_other _ _ (by simp [next2]; exact n4), Mem.endBlock_other _ n2']
    have at30 : fr3.At 0 N .ptr := ⟨by simp [fr3, fr2, fr1, fr, List.range', Frame.next, Frame.jump], rfl⟩
    have at32 : fr3.At 2 (N + 4) .ptr := ⟨by simp [fr3, fr2, fr1, fr, List.range', Frame.next, Frame.jump, next2], rfl⟩
    have own30 : m3.Own N :=
      Mem.Own.of_block_eq ((low3 _ (by omega) (by omega)).trans ((o2 _ (by omega)).trans (o1' _ (by omega)))) own10
    have rd30 : m3.read (.ptr N 0 0) .ptr = some (.ptr pb off 0) := by
      rw [read_of_block_eq ((low3 _ (by omega) (by omega)).trans ((o2 _ (by omega)).trans (o1' _ (by omega))))]
      exact rd10
    have rv3 : m3.read (.ptr pb (off + 0) 0) .ptr = some (.ptr hb 0 0) := by
      rw [read_of_block_eq (low3 _ (by omega) (by omega)), read2 _ _ _ _ plt, Nat.add_zero]; exact rv0
    have can3 : m3.CanRead (.ptr pb off 0) := canRead_of_block_eq (low3 _ (by omega) (by omega)) (can2 _ (root.canRead off))
    obtain ⟨m3', op3, hl3, r3', n3', c3', o3'⟩ := operand_field at30 own30 rd30 can3 rv3
    have own34 : m3'.Own (N + 4) := by
      refine Mem.Own.of_block_eq (o3' _ (by omega)) ?_
      have := Mem.own_alloc_fresh (m2.endBlock (N + 2)) .«local» MemTy.ptr.width; simpa [next2] using this
    obtain ⟨m4, hs4, own44, rd44, -, n4, o4⟩ := store_own (off := 0) (ty := .ptr) (v := .ptr hb 0 0) own34
      (by
        rw [o3' _ (by omega)]
        show 0 + 8 ≤ (((m2.endBlock (N + 2)).alloc _).blocks (N + 4)).size
        rw [show N + 4 = (m2.endBlock (N + 2)).next by simp [next2], size_fresh]
        exact Nat.le_refl _) rfl
    have stepA : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
        { mem := m4, made := k, stack := [fr3.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign op3 (write_var at32 hs4))
    have stepR : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
        { mem := m4.release fr3.next, made := k, stack := [], status := .ret (some (.ptr hb 0 0)) } :=
      step_ret rfl rfl rfl (operand_var at32.next own44 rd44)
    have hrunR : P.run orc 6 (getFn_2.call m [.ptr pb off 0] k) =
        { mem := m4.release fr3.next, made := k, stack := [], status := .ret (some (.ptr hb 0 0)) } := by
      rw [show 6 = 3 + 3 from rfl, hrun, show (if (1 : Int) = 0 then (1 : Nat) else 2) = 2 from rfl, run_three, stepL, stepA, stepR]
    refine ⟨6, .ret (some (.ptr hb 0 0)), by rw [hrunR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrunR]
    have locF : fr3.next.locals = [N, N + 3, N + 4] := by
      simp [fr3, fr2, fr1, fr, List.range', Frame.next, Frame.jump, next2, nextE]
    have relF : ∀ b, b < N → (m4.release fr3.next).blocks b = m3'.blocks b := fun b lt => by
      rw [Mem.release_other _ _ (by rw [locF]; simp; omega), o4 _ (by omega)]
    have readF : ∀ b off' t ty, b < N → (m4.release fr3.next).read (.ptr b off' t) ty = m.read (.ptr b off' t) ty := by
      intro b off' t ty lt
      rw [read_of_block_eq (relF b lt), r3', read_of_block_eq (low3 _ (by omega) (by omega)), read2 _ _ _ _ lt]
    refine ⟨y, hb, (TbcDs.BoxM.get_rep h.rep).1 y rfl, rfl, by rw [readF _ _ _ _ hlt]; exact hi.value,
      ⟨readF, fun q hq => ?_, fun _ _ _ e b lt ne => ?_, ?_⟩, ?_⟩
    · obtain ⟨b, off', t, rfl⟩ := hq.ptr
      have lt := fresh.lt_of_canRead hq
      exact canRead_of_block_eq (relF b lt) (c3' _ (canRead_of_block_eq (low3 _ (by omega) (by omega)) (can2 _ hq)))
    · cases e
      rw [relF b lt, o3' _ ne, low3 _ (by omega) (by omega), low2 b lt ne]
    · exact (((fresh2.endBlock _).alloc _).load hl3 |>.store hs4).release _
    · have c4 : Confined N m4 ((fr.locals.set 1 mE.next).set 2 m2.next) :=
        ((conf2.live (x := 2) (by simp [fr, List.range']) _).of_alive (alive_load hl3)).of_alive (alive_store hs4)
      exact c4.release

/-! ## What freeing a `Box`'s value keeps -/

/-- Below `N`, `m'` is `m` but for the 16 bytes at `p` and the blocks `gone` holds, which are freed:
as `Keeps`, with the freed blocks left out. -/
structure KeepsBut (N : Nat) (m m' : Mem) (p : Value) (gone : Nat → Prop) : Prop where
  read : ∀ b off t ty, b < N → ¬gone b → Outside p 16 b off ty → m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty
  can : ∀ b off t, b < N → ¬gone b → Apart p b → m.CanRead (.ptr b off t) → m'.CanRead (.ptr b off t)
  root : ∀ b k, b < N → ¬gone b → m.Root b k → m'.Root b k
  own : ∀ b, b < N → ¬gone b → m.Own b → m'.Own b
  kind : ∀ b, b < N → (m'.blocks b).kind = (m.blocks b).kind
  dead : ∀ b, b < N → (m.blocks b).alive = false → (m'.blocks b).alive = false

namespace KeepsBut

variable {N : Nat} {m m' m'' : Mem} {p : Value} {gone : Nat → Prop}

theorem of_keeps (k : Keeps N m m' p 16) : KeepsBut N m m' p gone :=
  ⟨fun b off t ty lt _ o => k.read b off t ty lt o, fun b off t lt _ a c => k.can b off t lt a c,
   fun b k' lt _ r => k.root b k' lt r, fun b lt _ o => k.own b lt o, k.kind, k.dead⟩

/-- A call that wrote only into a block that goes. -/
theorem of_keeps_in {q : Value} {n : Nat} (k : Keeps N m m' q n) (hq : ∀ qb off t, q = .ptr qb off t → gone qb) :
    KeepsBut N m m' p gone :=
  ⟨fun b off t ty lt ng _ => k.read b off t ty lt fun qb _ _ e => Or.inl fun e' => ng (e' ▸ hq qb _ _ e),
   fun b off t lt ng _ c => k.can b off t lt (fun qb _ _ e e' => ng (e' ▸ hq qb _ _ e)) c,
   fun b k' lt _ r => k.root b k' lt r, fun b lt _ o => k.own b lt o, k.kind, k.dead⟩

/-- Memories whose blocks below `N` that do not go are equal, and whose kinds are. -/
theorem of_blocks (e : ∀ b, b < N → ¬gone b → m'.blocks b = m.blocks b)
    (kind : ∀ b, b < N → (m'.blocks b).kind = (m.blocks b).kind)
    (dead : ∀ b, b < N → (m.blocks b).alive = false → (m'.blocks b).alive = false) : KeepsBut N m m' p gone :=
  ⟨fun b off t ty lt ng _ => read_of_block_eq (e b lt ng) off t ty,
   fun b _ _ lt ng _ c => canRead_of_block_eq (e b lt ng) c,
   fun b _ lt ng r => Mem.Root.of_block_eq (e b lt ng) r,
   fun b lt ng o => Mem.Own.of_block_eq (e b lt ng) o, kind, dead⟩

theorem trans (h : KeepsBut N m m' p gone) (h' : KeepsBut N m' m'' p gone) : KeepsBut N m m'' p gone :=
  ⟨fun b off t ty lt ng o => by rw [h'.read b off t ty lt ng o, h.read b off t ty lt ng o],
   fun b off t lt ng a c => h'.can b off t lt ng a (h.can b off t lt ng a c),
   fun b k lt ng r => h'.root b k lt ng (h.root b k lt ng r),
   fun b lt ng o => h'.own b lt ng (h.own b lt ng o),
   fun b lt => by rw [h'.kind b lt, h.kind b lt], fun b lt d => h'.dead b lt (h.dead b lt d)⟩

theorem mono {N' : Nat} (h : KeepsBut N m m' p gone) (le : N' ≤ N) : KeepsBut N' m m' p gone :=
  ⟨fun b off t ty lt ng o => h.read b off t ty (by omega) ng o, fun b off t lt ng a c => h.can b off t (by omega) ng a c,
   fun b k lt ng r => h.root b k (by omega) ng r, fun b lt ng o => h.own b (by omega) ng o, fun b lt => h.kind b (by omega),
   fun b lt d => h.dead b (by omega) d⟩

end KeepsBut

/-! ## `drop`, the destructor and `reset` -/

/-- The heap block `hb` goes when the `Box` at `p` holds a value there. -/
def Gone (m : Mem) (p : Value) (x : Option Int) (hb : Nat) : Prop := x ≠ none ∧ m.read p .ptr = some (.ptr hb 0 0)

/-- What `drop` needs: a fresh memory, and `this` designating a `Box` whose model is `bx`, holding
`x`. -/
def DropPre (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p] ∧ BoxAt m p bx x

/-- It returns, the `Box` modeled by what `BoxM.drop` gives, null, its allocator as it was; the value's
heap block, if any, freed through `free`; every other block below `m.next` as it was but for `this`'s
16 bytes, up to permissions; its locals dead again. It neither traps nor throws. -/
def DropPost (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ bx', bx.drop = .ok bx' ∧ BoxAt m' p bx' none ∧
      m'.read (p.shift 8) .ptr = m.read (p.shift 8) .ptr ∧ KeepsBut m.next m m' p (Gone m p x) ∧
      (∀ hb, Gone m p x hb → (m'.blocks hb).alive = false) ∧ m'.Fresh ∧ m'.DeadFrom m.next
  | _, _ => False

theorem drop_correct (P : Program) (nf : P.find "free" = none)
    (found_d : P.find TbcHeap.Lowered.DsInt.destroy_atFn.name = some TbcHeap.Lowered.DsInt.destroy_atFn)
    (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (found_f : P.find deallocateFn_2.name = some deallocateFn_2) (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P dropFn (DropPre p bx x) (DropPost p bx x) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨pb, off, n, hp, root, fits⟩ := h.root
  subst hp
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : dropFn.accepts [.ptr pb off 0] = true := rfl
  let N := m.next
  let mE := (m.allocLocals dropFn.locals [.ptr pb off 0]).1
  let fr : Frame := { func := dropFn, locals := List.range' N 3 }
  have hcall : dropFn.call m [.ptr pb off 0] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 3 := allocLocals_next _ _ _
  have lowE : ∀ b, (b < N ∨ N + 3 ≤ b) → mE.blocks b = m.blocks b := fun b h => allocLocals_other _ _ _ b h
  have e0 := allocLocals_at m dropFn.locals [.ptr pb off 0] 0 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  have freshE : mE.Fresh := fresh.allocLocals _ _
  -- `live 1`, and `value_ != nullptr` into it.
  let m1 := (mE.endBlock (N + 1)).alloc (Blk.fresh .«local» bool.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr1], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val bool) (by simp [fr, List.range']) rfl)
  have low1 : ∀ b, b < N → m1.blocks b = m.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp [nextE]; omega), Mem.endBlock_other _ (by omega), lowE _ (Or.inl lt)]
  have own10 : m1.Own N := Mem.Own.of_block_eq (by rw [Mem.alloc_other _ _ (by simp [nextE]), Mem.endBlock_other _ (by omega)]) own0
  have rd10 : m1.read (.ptr N 0 0) .ptr = some (.ptr pb off 0) := by
    rw [read_of_block_eq (b := N) (m := mE) (by rw [Mem.alloc_other _ _ (by simp [nextE]), Mem.endBlock_other _ (by omega)])]
    exact rd0
  have at10 : fr1.At 0 N .ptr := ⟨by simp [fr1, fr, List.range', Frame.next], rfl⟩
  have at11 : fr1.At 1 (N + 3) bool := ⟨by simp [fr1, fr, List.range', Frame.next, nextE], rfl⟩
  have own13 : m1.Own (N + 3) := by have := Mem.own_alloc_fresh (mE.endBlock (N + 1)) .«local» bool.width; simpa [nextE] using this
  have size13 : (m1.blocks (N + 3)).size = 1 := by
    show (((mE.endBlock (N + 1)).alloc _).blocks (N + 3)).size = 1
    rw [show N + 3 = (mE.endBlock (N + 1)).next by simp [nextE], size_fresh]; rfl
  obtain ⟨v0, rv0, vnone, vsome⟩ := h.value_read
  have rv01 : m1.read (.ptr pb (off + 0) 0) .ptr = some v0 := by rw [Nat.add_zero, read_of_block_eq (low1 pb plt)]; exact rv0
  have can1 : m1.CanRead (.ptr pb off 0) := canRead_of_block_eq (low1 pb plt) (root.canRead off)
  obtain ⟨m1', op1, hl1, r1', n1', c1', o1'⟩ := operand_field at10 own10 rd10 can1 rv01
  have cmp : ∃ c : Int, m1'.ptrCmp .ne v0 .null = .ok c ∧ (x = none → c = 0) ∧ (∀ y, x = some y → c = 1) := by
    cases x with
    | none => rw [vnone rfl]; exact ⟨0, rfl, fun _ => rfl, fun _ e => by cases e⟩
    | some y =>
      obtain ⟨hb, rfl, hi⟩ := vsome y rfl
      have hlt : hb < m.next := Nat.lt_of_not_le fun le => by have := fresh hb le; rw [hi.own.1] at this; cases this
      have al : (m1'.blocks hb).alive = true := by
        by_cases e : hb = pb
        · subst e; exact (Mem.read_bounds (r1' ▸ rv01)).1
        · rw [o1' _ e, low1 _ hlt]; exact hi.own.1
      exact ⟨1, by simp [Mem.ptrCmp, ptrEq_ptr_null al], (fun e => by cases e), fun _ _ => rfl⟩
  obtain ⟨c, hc, cnone, csome⟩ := cmp
  have own13' : m1'.Own (N + 3) := Mem.Own.of_block_eq (o1' _ (by omega)) own13
  obtain ⟨m2, hs2, own23, rd23, -, n2, o2⟩ := store_own (off := 0) (ty := bool) (v := .int c) own13'
    (by rw [o1' _ (by omega), size13]; simp [MemTy.width]) (by
      cases x with
      | none => rw [cnone rfl]; rfl
      | some y => rw [csome y rfl]; rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (by
      simp only [Mem.rvalue, op1, Res.ok_bind, operand_null, hc, Res.pure_eq]) (write_var at11 hs2))
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr1.next.jump (if c = 0 then 2 else 1)], status := .running } :=
    step_branch rfl rfl rfl (int_var at11.next own23 rd23)
  have hrun : ∀ j, P.run orc (3 + j) (dropFn.call m [.ptr pb off 0] k) =
      P.run orc j { mem := m2, made := k, stack := [fr1.next.jump (if c = 0 then 2 else 1)], status := .running } := by
    intro j; rw [hcall, run_add, run_three, step1, step2, step3]
  -- Up to `m2`, `get` has only read `this`'s block.
  have low2 : ∀ b, b < N → b ≠ pb → m2.blocks b = m.blocks b := fun b lt ne => by
    rw [o2 _ (by omega), o1' _ ne, low1 _ lt]
  have read2 : ∀ b off' t ty, b < N → m2.read (.ptr b off' t) ty = m.read (.ptr b off' t) ty := by
    intro b off' t ty lt
    rw [read_of_block_eq (b := b) (m := m1') (o2 _ (by omega)), r1', read_of_block_eq (low1 b lt)]
  have can2 : ∀ q, m.CanRead q → m2.CanRead q := by
    intro q hq
    obtain ⟨b, off', t, rfl⟩ := hq.ptr
    have lt := fresh.lt_of_canRead hq
    exact canRead_of_block_eq (o2 _ (by omega)) (c1' _ (canRead_of_block_eq (low1 b lt) hq))
  have fresh2 : m2.Fresh := (((freshE.endBlock _).alloc _).load hl1).store hs2
  have conf2 : Confined N m2 (fr.locals.set 1 mE.next) :=
    (((Confined.of_fresh freshE fun b le lt => by
      rw [nextE] at lt; simp only [fr, List.mem_range'_1]; omega : Confined N mE fr.locals).live (x := 1)
      (by simp [fr, List.range']) _).of_alive (alive_load hl1)).of_alive (alive_store hs2)
  obtain ⟨bx', hdrop, rep'⟩ := TbcDs.BoxM.drop_rep h.rep
  have keep2 : Keeps N m m2 (.ptr pb off 0) 16 :=
    (((Keeps.of_blocks low1).trans (Keeps.of_load hl1)).trans (Keeps.of_blocks fun b lt => o2 _ (by omega)))
  obtain ⟨q, rq, aq⟩ := h.memory
  rw [Value.shift] at rq
  cases x with
  | none =>
    have c0 := cnone rfl
    subst c0
    have stepE : P.run orc 1 { mem := m2, made := k, stack := [fr1.next.jump 2], status := .running } =
        { mem := m2.release (fr1.next.jump 2), made := k, stack := [], status := .ret none } := by
      rw [run_one]; exact step_ret_none rfl rfl rfl
    have hrunE : P.run orc 4 (dropFn.call m [.ptr pb off 0] k) =
        { mem := m2.release (fr1.next.jump 2), made := k, stack := [], status := .ret none } := by
      rw [show 4 = 3 + 1 from rfl, hrun, show (if (0 : Int) = 0 then (2 : Nat) else 1) = 2 from rfl, stepE]
    refine ⟨4, .ret none, by rw [hrunE]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrunE]
    have relF : ∀ b, b < N → (m2.release (fr1.next.jump 2)).blocks b = m2.blocks b := fun b lt =>
      Mem.release_other _ _ (by simp [fr1, fr, List.range', Frame.next, Frame.jump, nextE]; omega)
    have v0n := vnone rfl
    subst v0n
    refine ⟨bx', hdrop, ⟨rep', ⟨pb, off, n, rfl, Mem.Root.of_block_eq (relF pb plt) (keep2.root _ _ plt root), fits⟩,
      ⟨q, ?_, aq⟩, (fun _ e => by cases e), fun _ => ?_⟩, ?_, ?_, (fun _ g => absurd rfl g.1), (fresh2.release _),
      Confined.release conf2⟩
    · rw [Value.shift, read_of_block_eq (relF pb plt), read2 _ _ _ _ plt]; exact rq
    · rw [read_of_block_eq (relF pb plt), read2 _ _ _ _ plt]; exact rv0
    · rw [Value.shift, read_of_block_eq (relF pb plt), read2 _ _ _ _ plt]
    · exact KeepsBut.of_keeps (keep2.trans (Keeps.of_blocks relF))
  | some y =>
    have c1 := csome y rfl
    subst c1
    obtain ⟨hb, rfl, hi⟩ := vsome y rfl
    have hlt : hb < N := Nat.lt_of_not_le fun le => by have := fresh hb le; rw [hi.own.1] at this; cases this
    have hbpb : hb ≠ pb := fun e => by
      subst e; have := hi.size; rw [root.2.1] at this; omega
    have gone : ∀ b, Gone m (.ptr pb off 0) (some y) b ↔ b = hb := fun b =>
      ⟨fun g => by have := g.2; rw [rv0] at this; cases this; rfl, fun e => e ▸ ⟨by simp, rv0⟩⟩
    -- `std::destroy_at(value_)`.
    let frD := fr1.next.jump 1
    have locD : frD.locals = [N, N + 3, N + 2] := by simp [frD, fr1, fr, List.range', Frame.next, Frame.jump, nextE]
    have atD0 : frD.At 0 N .ptr := ⟨by rw [locD]; rfl, rfl⟩
    have own20 : m2.Own N := Mem.Own.of_block_eq ((o2 _ (by omega)).trans (o1' _ (by omega))) own10
    have rd20 : m2.read (.ptr N 0 0) .ptr = some (.ptr pb off 0) := by
      rw [read_of_block_eq ((o2 _ (by omega)).trans (o1' _ (by omega)))]; exact rd10
    have rv2 : m2.read (.ptr pb (off + 0) 0) .ptr = some (.ptr hb 0 0) := by rw [read2 _ _ _ _ plt, Nat.add_zero]; exact rv0
    obtain ⟨m2a, opA, hlA, rA, nA, cA, oA⟩ := operand_field atD0 own20 rd20 (can2 _ (root.canRead off)) rv2
    have evalD : m2.operands frD [.copy (.«at» 0 0 .ptr)] = .ok (m2a, [.ptr hb 0 0]) := by
      simp only [Mem.operands, opA, Res.ok_bind, Res.pure_eq]
    have bhb2 : m2a.blocks hb = m.blocks hb := by rw [oA _ hbpb, low2 _ hlt hbpb]
    have ownH : m2a.Own hb := Mem.Own.of_block_eq bhb2 hi.own
    have wH : m2a.CanWrite (.ptr hb 0 0) := ⟨hb, 0, 0, rfl, ownH.1, by rw [ownH.2]; exact Or.inr rfl,
      by rw [ownH.2]; exact Or.inr rfl⟩
    have fresh2a : m2a.Fresh := fresh2.load hlA
    obtain ⟨n3, r3, m3, hpost3, hafter3⟩ :=
      call_rule (o := orc) (s := { mem := m2, made := k, stack := [frD], status := .running })
        (TbcHeap.Lowered.OptionInt.destroy_at_correct P found_dd (.ptr hb 0 0)) rfl rfl rfl evalD found_d
        ⟨fresh2a, rfl, wH, .int y, by rw [read_of_block_eq bhb2]; exact hi.value⟩
    cases r3 with
    | trap => exact hpost3.elim
    | unwind e => exact hpost3.elim
    | ret rv3 =>
    obtain ⟨rfl, -, wr3⟩ := hpost3
    generalize hs3 : P.run orc n3 { mem := m2, made := k, stack := [frD], status := .running } = s3 at hafter3
    obtain ⟨sm3, k3, sstack3, sstatus3⟩ := s3
    obtain ⟨hm3, rfl, rfl⟩ := hafter3
    simp only at hm3
    subst sm3
    have stepR3 : P.step orc { mem := m3, made := k3, stack := [frD], status := .ret none } =
        { mem := m3, made := k3, stack := [frD.next], status := .running } := step_resume rfl
    have k3' := wr3.keeps
    have next2a : m2a.next = N + 4 := by rw [nA, n2, n1']; simp [m1, nextE]
    -- `live 2` and `memory_` into it.
    let m4 := (m3.endBlock (N + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let frL : Frame := { frD.next with locals := frD.next.locals.set 2 m3.next }.next
    have stepL : P.step orc { mem := m3, made := k3, stack := [frD.next], status := .running } =
        { mem := m4, made := k3, stack := [frL], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by rw [show frD.next.locals = frD.locals from rfl, locD]; rfl) rfl)
    have next3 : N + 4 ≤ m3.next := by have := wr3.next; omega
    have low4 : ∀ b, b ≠ N + 2 → b ≠ m3.next → m4.blocks b = m3.blocks b := fun b n2' nn => by
      rw [Mem.alloc_other _ _ (by simpa using nn), Mem.endBlock_other _ n2']
    have locL : frL.locals = [N, N + 3, m3.next] := by
      simp [frL, Frame.next, show frD.locals = [N, N + 3, N + 2] from locD]
    have atL0 : frL.At 0 N .ptr := ⟨by rw [locL]; rfl, rfl⟩
    have atL2 : frL.At 2 m3.next .ptr := ⟨by rw [locL]; rfl, rfl⟩
    have own30 : m3.Own N := k3'.own _ (by omega) (Mem.Own.of_block_eq (oA _ (by omega)) own20)
    have rd30 : m3.read (.ptr N 0 0) .ptr = some (.ptr pb off 0) := by
      rw [k3'.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
        read_of_block_eq (oA _ (by omega))]; exact rd20
    have own40 : m4.Own N := Mem.Own.of_block_eq (low4 _ (by omega) (by omega)) own30
    have rd40 : m4.read (.ptr N 0 0) .ptr = some (.ptr pb off 0) := by
      rw [read_of_block_eq (low4 _ (by omega) (by omega))]; exact rd30
    -- What `this`'s block reads after `destroy_at`: as before.
    have rdP : ∀ off' ty, m3.read (.ptr pb off' 0) ty = m.read (.ptr pb off' 0) ty := by
      intro off' ty
      rw [k3'.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (Ne.symm hbpb)), rA, read2 _ _ _ _ plt]
    have rootP3 : m3.Root pb n := k3'.root _ _ (by omega) (keep2.root _ _ plt root |> load_keeps_root hlA)
    have pb4 : m4.blocks pb = m3.blocks pb := low4 _ (by omega) (by omega)
    obtain ⟨m4a, opB, hlB, rB, nB, cB, oB⟩ := operand_field atL0 own40 rd40
      (canRead_of_block_eq pb4 (rootP3.canRead off)) (by rw [read_of_block_eq pb4, rdP]; exact rq)
    have own4n : m4a.Own m3.next := Mem.Own.of_block_eq (oB _ (by omega)) (Mem.own_alloc_fresh _ _ _)
    obtain ⟨m5, hs5, own5n, -, -, n5, o5⟩ := store_own (off := 0) (ty := .ptr) (v := q) own4n
      (by rw [oB _ (by omega)]; show 0 + 8 ≤ (((m3.endBlock (N + 2)).alloc _).blocks (m3.endBlock (N + 2)).next).size
          rw [size_fresh]; exact Nat.le_refl _) aq
    have stepB : P.step orc { mem := m4, made := k3, stack := [frL], status := .running } =
        { mem := m5, made := k3, stack := [frL.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign opB (write_var atL2 hs5))
    -- `memory_->deallocate(value_, 4, 4)`.
    have pb5 : m5.blocks pb = m4a.blocks pb := o5 _ (by omega)
    have own50 : m5.Own N := Mem.Own.of_block_eq ((o5 _ (by omega)).trans (oB _ (by omega))) own40
    have rd50 : m5.read (.ptr N 0 0) .ptr = some (.ptr pb off 0) := by
      rw [read_of_block_eq ((o5 _ (by omega)).trans (oB _ (by omega)))]; exact rd40
    have rdP5 : ∀ off' ty, m5.read (.ptr pb off' 0) ty = m.read (.ptr pb off' 0) ty := by
      intro off' ty; rw [read_of_block_eq pb5, rB, read_of_block_eq pb4, rdP]
    have rootP4a : m4a.Root pb n := load_keeps_root hlB (Mem.Root.of_block_eq pb4 rootP3)
    have rootP5 : m5.Root pb n := Mem.Root.of_block_eq pb5 rootP4a
    obtain ⟨m5a, opC, hlC, rC, nC, cC, oC⟩ := operand_field atL0.next own50 rd50 (rootP5.canRead off)
      (by rw [rdP5, Nat.add_zero]; exact rv0)
    have evalF : m5.operands frL.next [.copy (.«at» 0 0 .ptr), .const 4, .const 4] = .ok (m5a, [.ptr hb 0 0, .int 4, .int 4]) := by
      simp only [Mem.operands, opC, operand_const, Res.ok_bind, Res.pure_eq]
    have bhb5 : m5a.blocks hb = m3.blocks hb := by
      rw [oC _ hbpb, o5 _ (by have := wr3.next; omega), oB _ hbpb, low4 _ (by omega) (by omega)]
    have kind5 : (m5a.blocks hb).kind = .heap := by
      rw [bhb5, k3'.kind _ (by omega), bhb2]; exact hi.heap
    have fresh5a : m5a.Fresh := (((((wr3.fresh.endBlock _).alloc _).load hlB).store hs5).load hlC)
    obtain ⟨n6, r6, m6, hpost6, hafter6⟩ :=
      call_rule (o := orc) (s := { mem := m5, made := k3, stack := [frL.next], status := .running })
        (deallocate_correct P nf (.ptr hb 0 0)) rfl rfl rfl evalF found_f
        ⟨fresh5a, 4, 4, rfl, by decide, by decide, by decide, by decide,
          Or.inr ⟨hb, 0, rfl, kind5, canWrite_of_block_eq bhb5 wr3.write⟩⟩
    cases r6 with
    | trap => exact hpost6.elim
    | unwind e => exact hpost6.elim
    | ret rv6 =>
    cases rv6 with
    | some _ => exact hpost6.elim
    | none =>
    have fr6 : Free m5a m6 (.ptr hb 0 0) := hpost6
    generalize hs6 : P.run orc n6 { mem := m5, made := k3, stack := [frL.next], status := .running } = s6 at hafter6
    obtain ⟨sm6, k6, sstack6, sstatus6⟩ := s6
    obtain ⟨hm6, rfl, rfl⟩ := hafter6
    simp only at hm6
    subst sm6
    have stepR6 : P.step orc { mem := m6, made := k6, stack := [frL.next], status := .ret none } =
        { mem := m6, made := k6, stack := [frL.next.next], status := .running } := step_resume rfl
    -- `value_ = nullptr`.
    have apN : ∀ b, b ≠ hb → Apart (.ptr hb 0 0) b := fun b ne _ _ _ e => by cases e; exact ne
    have next5a : N + 4 ≤ m5a.next := by
      have : m4.next = m3.next + 1 := by simp [m4]
      rw [nC, n5, nB, this]; omega
    have b6 : ∀ b, b < m5a.next → b ≠ hb → m6.blocks b = m5a.blocks b := fun b lt ne => fr6.low b lt (apN b ne)
    have own60 : m6.Own N := Mem.Own.of_block_eq ((b6 _ (by omega) (by omega)).trans (oC _ (by omega))) own50
    have rd60 : m6.read (.ptr N 0 0) .ptr = some (.ptr pb off 0) := by
      rw [read_of_block_eq ((b6 _ (by omega) (by omega)).trans (oC _ (by omega)))]; exact rd50
    have rootP6 : m6.Root pb n :=
      Mem.Root.of_block_eq (b6 _ (by omega) (by omega)) (load_keeps_root hlC rootP5)
    have off0 : m6.offset (.ptr pb off 0) ((0 : Nat) : Int) 1 = .ok (.ptr pb off 0) := by
      simpa using offset_in (m := m6) (t := 0) 0 rootP6.1 (by rw [rootP6.2.1]; omega)
    obtain ⟨m7, hs7, w7, rd7, -, n7, o7⟩ := store_canWrite (Mem.Root.canWrite rootP6 off) (ty := .ptr) (v := .null)
      (by rw [rootP6.2.1, ptr_width]; omega) rfl
    have stepW : P.step orc { mem := m6, made := k6, stack := [frL.next.next], status := .running } =
        { mem := m7, made := k6, stack := [frL.next.next.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_use operand_null) (write_at atL0.next.next own60 rd60 off0 hs7))
    have stepG : P.step orc { mem := m7, made := k6, stack := [frL.next.next.next], status := .running } =
        { mem := m7, made := k6, stack := [frL.next.next.next.jump 2], status := .running } :=
      step_goto rfl rfl rfl
    have stepE : P.step orc { mem := m7, made := k6, stack := [frL.next.next.next.jump 2], status := .running } =
        { mem := m7.release (frL.next.next.next.jump 2), made := k6, stack := [], status := .ret none } :=
      step_ret_none rfl rfl rfl
    have hrunF : P.run orc (3 + (n3 + (3 + (n6 + 4)))) (dropFn.call m [.ptr pb off 0] k) =
        { mem := m7.release (frL.next.next.next.jump 2), made := k6, stack := [], status := .ret none } := by
      rw [hrun, show (if (1 : Int) = 0 then (2 : Nat) else 1) = 1 from rfl, run_add, hs3, run_add, run_three, stepR3,
        stepL, stepB, run_add, hs6]
      show P.step orc (P.step orc (P.step orc (P.step orc _))) = _
      rw [stepR6, stepW, stepG, stepE]
    refine ⟨_, .ret none, by rw [hrunF]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrunF]
    -- The result.
    have locF : (frL.next.next.next.jump 2).locals = [N, N + 3, m3.next] := locL
    have relF : ∀ b, b < N → (m7.release (frL.next.next.next.jump 2)).blocks b = m7.blocks b := fun b lt =>
      Mem.release_other _ _ (by rw [locF]; simp; omega)
    have pbF : (m7.release (frL.next.next.next.jump 2)).blocks pb = m7.blocks pb := relF pb plt
    have rd8 : (m7.release (frL.next.next.next.jump 2)).read (.ptr pb (off + 8) 0) .ptr = some q := by
      rw [read_of_block_eq pbF, read_store_disjoint hs7 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; exact Or.inr (by rw [ptr_width]; omega)), read_of_block_eq (b6 _ (by omega) (by omega)), rC, rdP5]
      exact rq
    have keepW : Keeps N m6 m7 (.ptr pb off 0) 16 := Keeps.of_store hs7 (fun _ _ _ _ _ _ hp hq => by
      cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by rw [ptr_width]; omega⟩) ⟨_, _, _, rfl⟩
    have ng : ∀ b, ¬Gone m (.ptr pb off 0) (some y) b → b ≠ hb := fun b g e => g ((gone b).2 e)
    refine ⟨bx', hdrop, ⟨rep', ⟨pb, off, n, rfl, Mem.Root.of_block_eq pbF (keepW.root _ _ plt rootP6), fits⟩,
      ⟨q, by rw [Value.shift]; exact rd8, aq⟩, (fun _ e => by cases e), fun _ => ?_⟩, ?_, ?_, ?_,
      (fr6.fresh.store hs7).release _, ?_⟩
    · rw [read_of_block_eq pbF]; exact rd7
    · rw [Value.shift, rd8, ← rq]
    · have kb1 : KeepsBut N m m2a (.ptr pb off 0) (Gone m (.ptr pb off 0) (some y)) :=
        KeepsBut.of_keeps (keep2.trans (Keeps.of_load hlA))
      have kb2 : KeepsBut N m2a m3 (.ptr pb off 0) (Gone m (.ptr pb off 0) (some y)) :=
        KeepsBut.of_keeps_in (k3'.mono (by omega)) (fun _ _ _ e => by cases e; exact (gone hb).2 rfl)
      have kb3 : KeepsBut N m3 m5a (.ptr pb off 0) (Gone m (.ptr pb off 0) (some y)) :=
        KeepsBut.of_keeps ((((Keeps.of_blocks fun b lt => low4 b (by omega) (by omega)).trans (Keeps.of_load hlB)).trans
          (Keeps.of_blocks fun b lt => o5 b (by omega))).trans (Keeps.of_load hlC))
      have kb4 : KeepsBut N m5a m6 (.ptr pb off 0) (Gone m (.ptr pb off 0) (some y)) :=
        KeepsBut.of_blocks (fun b lt g => b6 b (by omega) (ng b g)) (fun b lt => fr6.kind b (by omega)) (fun b lt d => by
          by_cases e : b = hb
          · rw [e]; exact fr6.freed hb 0 0 rfl
          · rw [b6 b (by omega) e]; exact d)
      have kb5 : KeepsBut N m6 (m7.release (frL.next.next.next.jump 2)) (.ptr pb off 0) (Gone m (.ptr pb off 0) (some y)) :=
        (KeepsBut.of_keeps keepW).trans (KeepsBut.of_blocks (fun b lt _ => relF b lt) (fun b lt => by rw [relF b lt])
          (fun b lt d => by rw [relF b lt]; exact d))
      exact (((kb1.trans kb2).trans kb3).trans kb4).trans kb5
    · intro hb' g
      rw [(gone hb').1 g, relF hb hlt, o7 _ hbpb]
      exact fr6.freed hb 0 0 rfl
    · have cA : Confined N m2a (fr.locals.set 1 mE.next) := conf2.of_alive (alive_load hlA)
      have c3 : Confined N m3 (fr.locals.set 1 mE.next) := cA.call k3' wr3.dead
      have c5 : Confined N m5a ((fr.locals.set 1 mE.next).set 2 m3.next) :=
        (((c3.live (x := 2) (by simp [fr, List.range']) _).of_alive (alive_load hlB)).of_alive (alive_store hs5)).of_alive
          (alive_load hlC)
      have c6 : Confined N m6 ((fr.locals.set 1 mE.next).set 2 m3.next) := by
        intro b le al
        by_cases lt : b < m5a.next
        · by_cases e : b = hb
          · omega
          · rw [b6 b lt e] at al; exact c5 b le al
        · rw [fr6.dead b (by omega)] at al; cases al
      have c7 := c6.of_alive (alive_store hs7)
      exact c7.release

/-- A `Box` in a block that did not change is the same `Box`. -/
theorem BoxAt.of_block_eq {m m' : Mem} {p : Value} {bx : TbcDs.BoxM Int} {x : Option Int} (h : BoxAt m p bx x)
    (e : ∀ b, (∃ pb off t, p = .ptr pb off t ∧ b = pb) ∨ (∃ y hb, x = some y ∧ m.read p .ptr = some (.ptr hb 0 0) ∧ b = hb) →
      m'.blocks b = m.blocks b) : BoxAt m' p bx x := by
  obtain ⟨pb, off, n, rfl, root, fits⟩ := h.root
  have ep := e pb (Or.inl ⟨pb, off, 0, rfl, rfl⟩)
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, ⟨pb, off, n, rfl, Mem.Root.of_block_eq ep root, fits⟩, ⟨q, by rw [Value.shift, read_of_block_eq ep]; exact rq, aq⟩,
    fun y hy => ?_, fun hx => by rw [read_of_block_eq ep]; exact h.empty hx⟩
  obtain ⟨hb, rd, hi⟩ := h.value y hy
  have eh := e hb (Or.inr ⟨y, hb, hy, rd, rfl⟩)
  exact ⟨hb, by rw [read_of_block_eq ep]; exact rd, ⟨Mem.Own.of_block_eq eh hi.own, by rw [eh]; exact hi.heap,
    by rw [eh]; exact hi.size, by rw [read_of_block_eq eh]; exact hi.value⟩⟩

/-- `~Box()` and `reset()` call `drop()` on `this`, and return. -/
theorem drops_correct (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = [{ stmts := [.call none dropFn.name [.copy (.var 0)]], term := .ret none, unwind := none }])
    (nf : P.find "free" = none)
    (found_d : P.find TbcHeap.Lowered.DsInt.destroy_atFn.name = some TbcHeap.Lowered.DsInt.destroy_atFn)
    (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (found_f : P.find deallocateFn_2.name = some deallocateFn_2) (found : P.find dropFn.name = some dropFn)
    (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P f (DropPre p bx x) (DropPost p bx x) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨pb, off, n, hpp, root, fits⟩ := h.root
  subst hpp
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : f.accepts [.ptr pb off 0] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let N := m.next
  let mE := (m.allocLocals f.locals [.ptr pb off 0]).1
  let fr : Frame := { func := f, locals := List.range' N 1 }
  have hcall : f.call m [.ptr pb off 0] k = { mem := mE, made := k, stack := [fr], status := .running } := by
    rw [call_of_accepts k acc]; simp only [mE, fr, N, hl]; rfl
  have nextE : mE.next = N + 1 := by simp [mE, allocLocals_next, hl, N]
  have lowE : ∀ b, b < N → mE.blocks b = m.blocks b := fun b lt => allocLocals_other _ _ _ b (Or.inl lt)
  have e0 := allocLocals_at m f.locals [.ptr pb off 0] 0 (.val .ptr) (by rw [hl]; rfl)
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  have at0 : fr.At 0 N .ptr := ⟨by simp [fr, List.range'], by simp [fr, hl]⟩
  have eval : mE.operands fr [.copy (.var 0)] = .ok (mE, [.ptr pb off 0]) := by
    simp only [Mem.operands, operand_var at0 own0 rd0, Res.ok_bind, Res.pure_eq]
  have hE : BoxAt mE (.ptr pb off 0) bx x := h.of_block_eq fun b hb' => by
    rcases hb' with ⟨_, _, _, e, rfl⟩ | ⟨y, hb'', hy, rd, rfl⟩
    · cases e; exact lowE _ plt
    · obtain ⟨hb3, rd3, hi⟩ := h.value y hy
      rw [rd] at rd3; cases rd3
      exact lowE _ (Nat.lt_of_not_le fun le => by have := fresh _ le; rw [hi.own.1] at this; cases this)
  have stmt0 : fr.stmt? = some (.call none dropFn.name [.copy (.var 0)]) := by simp [Frame.stmt?, fr, hb]
  obtain ⟨n1, r1, m1, hpost, hafter⟩ :=
    call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
      (drop_correct P nf found_d found_dd found_f (.ptr pb off 0) bx x) rfl rfl stmt0 eval found
      ⟨fresh.allocLocals _ _, rfl, hE⟩
  cases r1 with
  | trap => exact hpost.elim
  | unwind e => exact hpost.elim
  | ret rv =>
  cases rv with
  | some _ => exact hpost.elim
  | none =>
  obtain ⟨bx', hd, hbox, h8, kb, freed, fresh1, dead1⟩ := hpost
  generalize hs : P.run orc n1 { mem := mE, made := k, stack := [fr], status := .running } = s1 at hafter
  obtain ⟨sm, k1, sstack, sstatus⟩ := s1
  obtain ⟨hm, rfl, rfl⟩ := hafter
  simp only at hm
  subst sm
  have hrun : P.run orc (n1 + 2) (f.call m [.ptr pb off 0] k) =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } := by
    rw [hcall, run_add, hs, run_two, step_resume stmt0]
    exact step_ret_none (blk := { stmts := [.call none dropFn.name [.copy (.var 0)]], term := .ret none, unwind := none })
      (by simp [fr, Frame.next, hb]) (by simp [fr, Frame.next]) rfl
  refine ⟨n1 + 2, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have rel : ∀ b, b < N → (m1.release fr.next).blocks b = m1.blocks b := fun b lt =>
    Mem.release_other _ _ (by simp [fr, Frame.next, List.range']; omega)
  have gone : ∀ b, Gone mE (.ptr pb off 0) x b ↔ Gone m (.ptr pb off 0) x b := fun b => by
    simp only [Gone, read_of_block_eq (lowE pb plt)]
  refine ⟨bx', hd, ?_, ?_, ?_, fun b g => ?_, fresh1.release _, ?_⟩
  · refine hbox.of_block_eq fun b hb' => ?_
    rcases hb' with ⟨_, _, _, e, rfl⟩ | ⟨y, _, hy, _, _⟩
    · cases e; exact rel _ plt
    · cases hy
  · rw [Value.shift] at h8 ⊢
    rw [read_of_block_eq (rel pb plt), h8, read_of_block_eq (lowE pb plt)]
  · have kb' : KeepsBut N mE m1 (.ptr pb off 0) (Gone m (.ptr pb off 0) x) :=
      ⟨fun b off' t ty lt ng o => kb.read b off' t ty (by omega) (fun g => ng ((gone b).1 g)) o,
       fun b off' t lt ng a c => kb.can b off' t (by omega) (fun g => ng ((gone b).1 g)) a c,
       fun b k' lt ng r => kb.root b k' (by omega) (fun g => ng ((gone b).1 g)) r,
       fun b lt ng o => kb.own b (by omega) (fun g => ng ((gone b).1 g)) o,
       fun b lt => kb.kind b (by omega), fun b lt d => kb.dead b (by omega) d⟩
    exact ((KeepsBut.of_blocks (fun b lt _ => lowE b lt) (fun b lt => by rw [lowE b lt])
      (fun b lt d => by rw [lowE b lt]; exact d)).trans kb').trans
      (KeepsBut.of_blocks (fun b lt _ => rel b lt) (fun b lt => by rw [rel b lt]) (fun b lt d => by rw [rel b lt]; exact d))
  · have g' := (gone b).2 g
    have := freed b g'
    have lt : b < N := by
      obtain ⟨gx, rd⟩ := g
      obtain ⟨y, rfl⟩ : ∃ y, x = some y := by cases x with | none => exact absurd rfl gx | some y => exact ⟨y, rfl⟩
      obtain ⟨hb3, rd3, hi⟩ := h.value y rfl
      rw [rd] at rd3; cases rd3
      exact Nat.lt_of_not_le fun le => by have := fresh _ le; rw [hi.own.1] at this; cases this
    rw [rel b lt]; exact this
  · intro b le
    by_cases e : b = N
    · exact Mem.release_local _ _ (by simp [fr, Frame.next, List.range', e])
    · rw [Mem.release_other _ _ (by simp [fr, Frame.next, List.range']; omega)]
      exact dead1 b (by rw [nextE]; omega)

/-- What the destructor leaves: what `drop` does, but nothing of the object's own 16 bytes. Clang marks
`this` of a destructor `dead_on_return(16)`, so LLVM may drop the stores `drop` makes to them: after the
call they hold nothing a caller may read. `BoxM.drop` gives the model's `Box`, which no memory represents
any more. -/
def DtorPost (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ bx', bx.drop = .ok bx' ∧ KeepsBut m.next m m' p (Gone m p x) ∧
      (∀ hb, Gone m p x hb → (m'.blocks hb).alive = false) ∧ m'.Fresh ∧ m'.DeadFrom m.next
  | _, _ => False

theorem dtor_correct (P : Program) (nf : P.find "free" = none)
    (found_d : P.find TbcHeap.Lowered.DsInt.destroy_atFn.name = some TbcHeap.Lowered.DsInt.destroy_atFn)
    (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (found_f : P.find deallocateFn_2.name = some deallocateFn_2) (found : P.find dropFn.name = some dropFn)
    (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P _BoxFn (DropPre p bx x) (DtorPost p bx x) := by
  intro orc m vs k hpre
  obtain ⟨n, r, he, hp⟩ := drops_correct P _BoxFn rfl rfl rfl nf found_d found_dd found_f found p bx x orc m vs k hpre
  refine ⟨n, r, he, ?_⟩
  cases r with
  | ret v =>
    cases v with
    | none =>
      obtain ⟨bx', hd, -, -, kb, freed, fresh', dead'⟩ := hp
      exact ⟨bx', hd, kb, freed, fresh', dead'⟩
    | some _ => exact hp.elim
  | trap => exact hp.elim
  | unwind _ => exact hp.elim

theorem reset_correct (P : Program) (nf : P.find "free" = none)
    (found_d : P.find TbcHeap.Lowered.DsInt.destroy_atFn.name = some TbcHeap.Lowered.DsInt.destroy_atFn)
    (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (found_f : P.find deallocateFn_2.name = some deallocateFn_2) (found : P.find dropFn.name = some dropFn)
    (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple P resetFn_2 (DropPre p bx x) (DropPost p bx x) :=
  drops_correct P resetFn_2 rfl rfl rfl nf found_d found_dd found_f found p bx x

/-! ## `std::exchange<int*, std::nullptr_t>` -/

/-- What `std::exchange(obj, nullptr)` needs: a fresh memory; `obj`, the root of a block of the
caller with 8 bytes there, holding the pointer `v`; and the `nullptr` argument, a pointer. -/
def XchgPre (o v z : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [o, z] ∧ (∃ ob off n, o = .ptr ob off 0 ∧ m.Root ob n ∧ off + 8 ≤ n) ∧ m.read o .ptr = some v ∧
    MemTy.ptr.admits v = true ∧ MemTy.ptr.admits z = true

/-- It returns `v`, and `obj` holds null; it writes only `obj`'s 8 bytes, and neither traps nor
throws. -/
def XchgPost (o v : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret r, m' => r = some v ∧ m'.read o .ptr = some .null ∧ Writes m m' o 8
  | _, _ => False

theorem __exchange_correct (P : Program) (o v z : Value) : Triple P __exchangeFn (XchgPre o v z) (XchgPost o v) := by
  intro orc m vs k ⟨fresh, hvs, ⟨ob, off, n, ho, root, fits⟩, rv, av, az⟩
  subst hvs ho
  have olt : ob < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : __exchangeFn.accepts [.ptr ob off 0, z] = true := by
    simp only [Func.accepts, __exchangeFn]; simp [az]; rfl
  let N := m.next
  let mE := (m.allocLocals __exchangeFn.locals [.ptr ob off 0, z]).1
  let fr : Frame := { func := __exchangeFn, locals := List.range' N 3 }
  have hcall : __exchangeFn.call m [.ptr ob off 0, z] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 3 := allocLocals_next _ _ _
  have lowE : ∀ b, b < N → mE.blocks b = m.blocks b := fun b lt => allocLocals_other _ _ _ b (Or.inl lt)
  have e0 := allocLocals_at m __exchangeFn.locals [.ptr ob off 0, z] 0 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  have freshE : mE.Fresh := fresh.allocLocals _ _
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr1], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by simp [fr, List.range']) rfl)
  have low1 : ∀ b, b < N + 2 → m1.blocks b = mE.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp [nextE]; omega), Mem.endBlock_other _ (by omega)]
  have at10 : fr1.At 0 N .ptr := ⟨by simp [fr1, fr, List.range', Frame.next], rfl⟩
  have at12 : fr1.At 2 (N + 3) .ptr := ⟨by simp [fr1, fr, List.range', Frame.next, nextE], rfl⟩
  have own10 : m1.Own N := Mem.Own.of_block_eq (low1 _ (by omega)) own0
  have rd10 : m1.read (.ptr N 0 0) .ptr = some (.ptr ob off 0) := by rw [read_of_block_eq (low1 _ (by omega))]; exact rd0
  have bo1 : m1.blocks ob = m.blocks ob := (low1 _ (by omega)).trans (lowE _ olt)
  obtain ⟨m1', op1, hl1, r1', n1', c1', o1'⟩ := operand_field at10 own10 rd10
    (canRead_of_block_eq bo1 (root.canRead off)) (by rw [Nat.add_zero, read_of_block_eq bo1]; exact rv)
  have own13 : m1'.Own (N + 3) := by
    refine Mem.Own.of_block_eq (o1' _ (by omega)) ?_
    have := Mem.own_alloc_fresh (mE.endBlock (N + 2)) .«local» MemTy.ptr.width; simpa [nextE] using this
  obtain ⟨m2, hs2, own23, rd23, -, n2, o2⟩ := store_own (off := 0) (ty := .ptr) (v := v) own13 (by
    rw [o1' _ (by omega)]
    show 0 + 8 ≤ (((mE.endBlock (N + 2)).alloc _).blocks (N + 3)).size
    rw [show N + 3 = (mE.endBlock (N + 2)).next by simp [nextE], size_fresh]; exact Nat.le_refl _) av
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign op1 (write_var at12 hs2))
  have own20 : m2.Own N := Mem.Own.of_block_eq ((o2 _ (by omega)).trans (o1' _ (by omega))) own10
  have rd20 : m2.read (.ptr N 0 0) .ptr = some (.ptr ob off 0) := by
    rw [read_of_block_eq ((o2 _ (by omega)).trans (o1' _ (by omega)))]; exact rd10
  have root2 : m2.Root ob n :=
    Mem.Root.of_block_eq (o2 _ (by omega)) (load_keeps_root hl1 (Mem.Root.of_block_eq bo1 root))
  have off0 : m2.offset (.ptr ob off 0) ((0 : Nat) : Int) 1 = .ok (.ptr ob off 0) := by
    simpa using offset_in (m := m2) (t := 0) 0 root2.1 (by rw [root2.2.1]; omega)
  obtain ⟨m3, hs3, w3, rd3, -, n3, o3⟩ := store_canWrite (Mem.Root.canWrite root2 off) (ty := .ptr) (v := .null)
    (by rw [root2.2.1, ptr_width]; omega) rfl
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m3, made := k, stack := [fr1.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use operand_null) (write_at at10.next own20 rd20 off0 hs3))
  have own33 : m3.Own (N + 3) := Mem.Own.of_block_eq (o3 _ (by omega)) own23
  have rd33 : m3.read (.ptr (N + 3) 0 0) .ptr = some v := by rw [read_of_block_eq (o3 _ (by omega))]; exact rd23
  have step4 : P.step orc { mem := m3, made := k, stack := [fr1.next.next], status := .running } =
      { mem := m3.release fr1.next.next, made := k, stack := [], status := .ret (some v) } :=
    step_ret rfl rfl rfl (operand_var at12.next.next own33 rd33)
  have hrun : P.run orc 4 (__exchangeFn.call m [.ptr ob off 0, z] k) =
      { mem := m3.release fr1.next.next, made := k, stack := [], status := .ret (some v) } := by
    rw [hcall]; show P.step orc (P.step orc (P.step orc (P.step orc _))) = _
    rw [step1, step2, step3, step4]
  refine ⟨4, .ret (some v), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have locF : fr1.next.next.locals = [N, N + 1, N + 3] := by simp [fr1, fr, List.range', Frame.next, nextE]
  have rel : ∀ b, b < N → (m3.release fr1.next.next).blocks b = m3.blocks b := fun b lt =>
    Mem.release_other _ _ (by rw [locF]; simp; omega)
  have fresh3 : m3.Fresh := ((((freshE.endBlock _).alloc _).load hl1).store hs2).store hs3
  refine ⟨rfl, by rw [read_of_block_eq (rel ob olt)]; exact rd3, ⟨?_, canWrite_of_block_eq (rel ob olt) w3,
    fresh3.release _, by rw [Mem.release_next, n3, n2, n1']; simp [m1, nextE]; omega, ?_⟩⟩
  · exact (((((Keeps.of_blocks fun b lt => (low1 b (by omega)).trans (lowE b lt)).trans (Keeps.of_load hl1)).trans
      (Keeps.of_blocks fun b lt => o2 b (by omega))).trans (Keeps.of_store hs3 (fun _ _ _ _ _ _ hp hq => by
        cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by rw [ptr_width]; omega⟩) ⟨_, _, _, rfl⟩)).trans
      (Keeps.of_blocks rel))
  · have c : Confined N m3 (fr.locals.set 2 mE.next) :=
      (((((Confined.of_fresh freshE fun b le lt => by
        rw [nextE] at lt; simp only [fr, List.mem_range'_1]; omega : Confined N mE fr.locals).live (x := 2)
        (by simp [fr, List.range']) _).of_alive (alive_load hl1)).of_alive (alive_store hs2)).of_alive (alive_store hs3))
    exact c.release

theorem exchange_correct (P : Program) (found : P.find __exchangeFn.name = some __exchangeFn) (o v z : Value) :
    Triple P exchangeFn (XchgPre o v z) (XchgPost o v) := by
  intro orc m vs k ⟨fresh, hvs, ⟨ob, off, n, ho, root, fits⟩, rv, av, az⟩
  subst hvs ho
  have olt : ob < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : exchangeFn.accepts [.ptr ob off 0, z] = true := by
    simp only [Func.accepts, exchangeFn]; simp [az]; rfl
  let N := m.next
  let mE := (m.allocLocals exchangeFn.locals [.ptr ob off 0, z]).1
  let fr : Frame := { func := exchangeFn, locals := List.range' N 3 }
  have hcall : exchangeFn.call m [.ptr ob off 0, z] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 3 := allocLocals_next _ _ _
  have lowE : ∀ b, b < N → mE.blocks b = m.blocks b := fun b lt => allocLocals_other _ _ _ b (Or.inl lt)
  have e0 := allocLocals_at m exchangeFn.locals [.ptr ob off 0, z] 0 _ rfl
  have e1 := allocLocals_at m exchangeFn.locals [.ptr ob off 0, z] 1 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  obtain ⟨own1, -, rd1⟩ := param_block mE .ptr _ (N + 1) e1 (Func.accepts_admits (i := 1) acc rfl rfl)
  have freshE : mE.Fresh := fresh.allocLocals _ _
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr1], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by simp [fr, List.range']) rfl)
  have low1 : ∀ b, b < N + 2 → m1.blocks b = mE.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp [nextE]; omega), Mem.endBlock_other _ (by omega)]
  have at10 : fr1.At 0 N .ptr := ⟨by simp [fr1, fr, List.range', Frame.next], rfl⟩
  have at11 : fr1.At 1 (N + 1) .ptr := ⟨by simp [fr1, fr, List.range', Frame.next], rfl⟩
  have at12 : fr1.At 2 (N + 3) .ptr := ⟨by simp [fr1, fr, List.range', Frame.next, nextE], rfl⟩
  have eval : m1.operands fr1 [.copy (.var 0), .copy (.var 1)] = .ok (m1, [.ptr ob off 0, z]) := by
    simp only [Mem.operands, operand_var at10 (Mem.Own.of_block_eq (low1 _ (by omega)) own0)
      (by rw [read_of_block_eq (low1 _ (by omega))]; exact rd0),
      operand_var at11 (Mem.Own.of_block_eq (low1 _ (by omega)) own1)
      (by rw [read_of_block_eq (low1 _ (by omega))]; exact rd1), Res.ok_bind, Res.pure_eq]
  have bo1 : m1.blocks ob = m.blocks ob := (low1 _ (by omega)).trans (lowE _ olt)
  have fresh1 : m1.Fresh := (freshE.endBlock _).alloc _
  obtain ⟨n2, r2, m2, hpost, hafter⟩ :=
    call_rule (o := orc) (s := { mem := m1, made := k, stack := [fr1], status := .running })
      (__exchange_correct P (.ptr ob off 0) v z) rfl rfl rfl eval found
      ⟨fresh1, rfl, ⟨ob, off, n, rfl, Mem.Root.of_block_eq bo1 root, fits⟩, by rw [read_of_block_eq bo1]; exact rv, av, az⟩
  cases r2 with
  | trap => exact hpost.elim
  | unwind e => exact hpost.elim
  | ret rv2 =>
  obtain ⟨rfl, rn, wr⟩ := hpost
  generalize hs : P.run orc n2 { mem := m1, made := k, stack := [fr1], status := .running } = s2 at hafter
  obtain ⟨sm, k2, sstack, sstatus⟩ := s2
  obtain ⟨hm, rfl, rfl⟩ := hafter
  simp only at hm
  subst sm
  have own23 : m2.Own (N + 3) := by
    refine wr.keeps.own _ (by simp [m1, nextE]) ?_
    have := Mem.own_alloc_fresh (mE.endBlock (N + 2)) .«local» MemTy.ptr.width; simpa [nextE] using this
  obtain ⟨m3, hs3, own33, rd33, -, n3, o3⟩ := store_own (off := 0) (ty := .ptr) (v := v) own23 (by
    rw [(wr.keeps.root _ _ (by simp [m1, nextE]) (by
      have := (Mem.own_alloc_fresh (mE.endBlock (N + 2)) .«local» MemTy.ptr.width).root
      simpa [nextE] using this)).2.1]
    show 0 + 8 ≤ (((mE.endBlock (N + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)).blocks (N + 3)).size
    rw [show N + 3 = (mE.endBlock (N + 2)).next by simp [nextE], size_fresh]; exact Nat.le_refl _) av
  have stepR : P.step orc { mem := m2, made := k2, stack := [fr1], status := .ret (some v) } =
      { mem := m3, made := k2, stack := [fr1.next], status := .running } := step_resume_some rfl (write_var at12 hs3)
  have stepE : P.step orc { mem := m3, made := k2, stack := [fr1.next], status := .running } =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some v) } :=
    step_ret rfl rfl rfl (operand_var at12.next own33 rd33)
  have hrun : P.run orc (1 + n2 + 2) (exchangeFn.call m [.ptr ob off 0, z] k) =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some v) } := by
    rw [hcall, run_add, run_add, run_one, step1, hs, run_two, stepR, stepE]
  refine ⟨_, .ret (some v), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have locF : fr1.next.locals = [N, N + 1, N + 3] := by simp [fr1, fr, List.range', Frame.next, nextE]
  have rel : ∀ b, b < N → (m3.release fr1.next).blocks b = m3.blocks b := fun b lt =>
    Mem.release_other _ _ (by rw [locF]; simp; omega)
  have next1 : m1.next = N + 4 := by simp [m1, nextE]
  refine ⟨rfl, by rw [read_of_block_eq (rel ob olt), read_of_block_eq (o3 _ (by omega))]; exact rn,
    ⟨?_, canWrite_of_block_eq ((rel ob olt).trans (o3 _ (by omega))) wr.write,
    (wr.fresh.store hs3).release _, by rw [Mem.release_next, n3]; have := wr.next; omega, ?_⟩⟩
  · exact ((Keeps.of_blocks fun b lt => (low1 b (by omega)).trans (lowE b lt)).trans (wr.keeps.mono (by omega))).trans
      (Keeps.of_blocks fun b lt => (rel b lt).trans (o3 b (by omega)))
  · have c1 : Confined N m1 (fr.locals.set 2 mE.next) := (Confined.of_fresh freshE fun b le lt => by
      rw [nextE] at lt; simp only [fr, List.mem_range'_1]; omega : Confined N mE fr.locals).live (x := 2)
      (by simp [fr, List.range']) _
    exact ((c1.call wr.keeps wr.dead).of_alive (alive_store hs3)).release

/-! ## Move assignment -/

theorem HeapInt.of_keeps {N : Nat} {m m' : Mem} {hb : Nat} {y : Int} {q : Value} {n : Nat} (h : HeapInt m hb y)
    (k : Keeps N m m' q n) (lt : hb < N) (ap : Apart q hb) : HeapInt m' hb y := by
  have root := k.root hb 4 lt (by rw [← h.size]; exact h.own.root)
  exact ⟨k.own hb lt h.own, by rw [k.kind hb lt]; exact h.heap, root.2.1,
    by rw [k.read _ _ _ _ lt (fun _ _ _ e => Or.inl (ap _ _ _ e))]; exact h.value⟩

theorem HeapInt.of_keepsBut {N : Nat} {m m' : Mem} {hb : Nat} {y : Int} {p : Value} {gone : Nat → Prop}
    (h : HeapInt m hb y) (k : KeepsBut N m m' p gone) (lt : hb < N) (ng : ¬gone hb) (ap : Apart p hb) :
    HeapInt m' hb y := by
  have root := k.root hb 4 lt ng (by rw [← h.size]; exact h.own.root)
  exact ⟨k.own hb lt ng h.own, by rw [k.kind hb lt]; exact h.heap, root.2.1,
    by rw [k.read _ _ _ _ lt ng (fun _ _ _ e => Or.inl (ap _ _ _ e))]; exact h.value⟩

/-- A heap block of a `Box` is not the block of a `Box` object: one holds 4 bytes, the other 16. -/
theorem HeapInt.ne_root {m : Mem} {hb b n off : Nat} {y : Int} (h : HeapInt m hb y) (r : m.Root b n) (fits : off + 16 ≤ n) :
    hb ≠ b := fun e => by subst e; have := h.size; rw [r.2.1] at this; omega

/-- A `Box` that a call writing elsewhere keeps. -/
theorem BoxAt.of_keeps {N : Nat} {m m' : Mem} {p q : Value} {n : Nat} {bx : TbcDs.BoxM Int} {x : Option Int}
    (h : BoxAt m p bx x) (k : Keeps N m m' q n)
    (plt : ∀ pb off t, p = .ptr pb off t → pb < N ∧ Outside q n pb off .ptr ∧ Outside q n pb (off + 8) .ptr)
    (hlt : ∀ y hb, x = some y → m.read p .ptr = some (.ptr hb 0 0) → hb < N ∧ Apart q hb) : BoxAt m' p bx x := by
  obtain ⟨pb, off, n', hp, root, fits⟩ := h.root
  subst hp
  obtain ⟨lt, o0, o8⟩ := plt pb off 0 rfl
  obtain ⟨qv, rq, aq⟩ := h.memory
  have r0 : m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := k.read _ _ _ _ lt o0
  refine ⟨h.rep, ⟨pb, off, n', rfl, k.root _ _ lt root, fits⟩, ⟨qv, by rw [Value.shift] at rq ⊢; rw [k.read _ _ _ _ lt o8]; exact rq, aq⟩,
    fun y hy => ?_, fun hx => by rw [r0]; exact h.empty hx⟩
  obtain ⟨hb, rd, hi⟩ := h.value y hy
  obtain ⟨hlt', ap⟩ := hlt y hb hy rd
  exact ⟨hb, by rw [r0]; exact rd, hi.of_keeps k hlt' ap⟩

/-- Two `Box`es apart: their objects do not overlap, and they do not hold one heap block. -/
def Sep (m : Mem) (p o : Value) (x xo : Option Int) : Prop :=
  (∀ pb poff pt ob ooff ot, p = .ptr pb poff pt → o = .ptr ob ooff ot → pb ≠ ob ∨ poff + 16 ≤ ooff ∨ ooff + 16 ≤ poff) ∧
    ∀ y y' hb hb', x = some y → xo = some y' → m.read p .ptr = some (.ptr hb 0 0) → m.read o .ptr = some (.ptr hb' 0 0) →
      hb ≠ hb'

/-- What `operator=(Box&&)` needs: a fresh memory; `this` and `other` designating `Box`es whose models
are `bx` and `bo`; and the two the same, or apart. -/
def MovePre (p o : Value) (bx bo : TbcDs.BoxM Int) (x xo : Option Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p, o] ∧ BoxAt m p bx x ∧ BoxAt m o bo xo ∧ (p = o ∨ Sep m p o x xo)

/-- It returns `this`. Assigned from itself, it changes nothing. Else `this` is modeled by what
`BoxM.moveFrom` gives, holding `other`'s value, and `other` by what it gives `other`, null; the value
`this` held, if any, is freed. Its locals end dead; it neither traps nor throws. -/
def MovePost (p o : Value) (bx bo : TbcDs.BoxM Int) (x xo : Option Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret r, m' => r = some p ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ (p = o → BoxAt m' p bx x) ∧
      (p ≠ o → ∃ b' o', bx.moveFrom bo = .ok (b', o') ∧ BoxAt m' p b' xo ∧ BoxAt m' o o' none ∧
        ∀ hb, Gone m p x hb → (m'.blocks hb).alive = false)
  | _, _ => False

/-- The lowered move assignment takes `other`'s value, through `std::exchange`, before it drops its
own: in the block that assigns, the call of `exchange` comes before the call of `drop`. -/
theorem moveAssign_takes_first :
    (operator_Fn_3.blocks[1]?.map (·.stmts.findIdx? fun st => st == .call (some (.var 6)) exchangeFn.name [.copy (.var 4), .addr 5])) =
        some (some 6) ∧
      (operator_Fn_3.blocks[1]?.map (·.stmts.findIdx? fun st => st == .call none dropFn.name [.copy (.var 0)])) =
        some (some 11) := by
  decide +kernel

set_option maxHeartbeats 1600000 in
theorem moveAssign_correct (P : Program) (nf : P.find "free" = none)
    (found_x : P.find exchangeFn.name = some exchangeFn) (found_xx : P.find __exchangeFn.name = some __exchangeFn)
    (found_d : P.find TbcHeap.Lowered.DsInt.destroy_atFn.name = some TbcHeap.Lowered.DsInt.destroy_atFn)
    (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (found_f : P.find deallocateFn_2.name = some deallocateFn_2) (found : P.find dropFn.name = some dropFn)
    (p o : Value) (bx bo : TbcDs.BoxM Int) (x xo : Option Int) :
    Triple P operator_Fn_3 (MovePre p o bx bo x xo) (MovePost p o bx bo x xo) := by
  intro orc m vs k ⟨fresh, hvs, hp, ho, sep⟩
  subst hvs
  obtain ⟨pb, poff, pn, hpp, rootp, fitsp⟩ := hp.root
  obtain ⟨ob, ooff, on, hoo, rooto, fitso⟩ := ho.root
  subst hpp hoo
  have plt : pb < m.next := fresh.lt_of_canRead (rootp.canRead poff)
  have olt : ob < m.next := fresh.lt_of_canRead (rooto.canRead ooff)
  have acc : operator_Fn_3.accepts [.ptr pb poff 0, .ptr ob ooff 0] = true := rfl
  let N := m.next
  let mE := (m.allocLocals operator_Fn_3.locals [.ptr pb poff 0, .ptr ob ooff 0]).1
  let fr : Frame := { func := operator_Fn_3, locals := List.range' N 8 }
  have hcall : operator_Fn_3.call m [.ptr pb poff 0, .ptr ob ooff 0] k =
      { mem := mE, made := k, stack := [fr], status := .running } := call_of_accepts k acc
  have nextE : mE.next = N + 8 := allocLocals_next _ _ _
  have lowE : ∀ b, b < N → mE.blocks b = m.blocks b := fun b lt => allocLocals_other _ _ _ b (Or.inl lt)
  have e0 := allocLocals_at m operator_Fn_3.locals [.ptr pb poff 0, .ptr ob ooff 0] 0 _ rfl
  have e1 := allocLocals_at m operator_Fn_3.locals [.ptr pb poff 0, .ptr ob ooff 0] 1 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  obtain ⟨own1, -, rd1⟩ := param_block mE .ptr _ (N + 1) e1
  have freshE : mE.Fresh := fresh.allocLocals _ _
  have confE : Confined N mE fr.locals :=
    Confined.of_fresh freshE fun b le lt => by rw [nextE] at lt; simp only [fr, List.mem_range'_1]; omega
  -- `live 2` and `this != &other` into it.
  let mA := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» bool.width)
  let frA : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have stepA : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := mA, made := k, stack := [frA], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val bool) (by simp [fr, List.range']) rfl)
  have lowA : ∀ b, b < N + 2 → mA.blocks b = mE.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp [nextE]; omega), Mem.endBlock_other _ (by omega)]
  have locA : frA.locals = [N, N + 1, N + 8, N + 3, N + 4, N + 5, N + 6, N + 7] := by
    simp [frA, fr, List.range', Frame.next, nextE]
  have atA0 : frA.At 0 N .ptr := ⟨by rw [locA]; rfl, rfl⟩
  have atA1 : frA.At 1 (N + 1) .ptr := ⟨by rw [locA]; rfl, rfl⟩
  have atA2 : frA.At 2 (N + 8) bool := ⟨by rw [locA]; rfl, rfl⟩
  have ownA0 : mA.Own N := Mem.Own.of_block_eq (lowA _ (by omega)) own0
  have ownA1 : mA.Own (N + 1) := Mem.Own.of_block_eq (lowA _ (by omega)) own1
  have rdA0 : mA.read (.ptr N 0 0) .ptr = some (.ptr pb poff 0) := by rw [read_of_block_eq (lowA _ (by omega))]; exact rd0
  have rdA1 : mA.read (.ptr (N + 1) 0 0) .ptr = some (.ptr ob ooff 0) := by
    rw [read_of_block_eq (lowA _ (by omega))]; exact rd1
  have bA : ∀ b, b < N → mA.blocks b = m.blocks b := fun b lt => (lowA b (by omega)).trans (lowE b lt)
  have cmp : ∃ c : Int, mA.ptrCmp .ne (.ptr pb poff 0) (.ptr ob ooff 0) = .ok c ∧
      (c = 0 ↔ Value.ptr pb poff 0 = Value.ptr ob ooff 0) ∧ (c = 0 ∨ c = 1) := by
    have alp : (mA.blocks pb).alive = true := by rw [bA pb plt]; exact rootp.1
    have alo : (mA.blocks ob).alive = true := by rw [bA ob olt]; exact rooto.1
    by_cases e : pb = ob
    · subst e
      refine ⟨if poff = ooff then 0 else 1, ?_, ?_, ?_⟩
      · by_cases h : poff = ooff <;> simp [Mem.ptrCmp, Mem.ptrEq, alp, h]
      · by_cases h : poff = ooff <;> simp [h]
      · by_cases h : poff = ooff <;> simp [h]
    · refine ⟨1, ?_, by simp [e], Or.inr rfl⟩
      have sp : poff < (mA.blocks pb).size := by rw [bA pb plt, rootp.2.1]; omega
      have so : ooff < (mA.blocks ob).size := by rw [bA ob olt, rooto.2.1]; omega
      simp [Mem.ptrCmp, Mem.ptrEq, alp, alo, e, sp, so]
  obtain ⟨c, hc, hc0, c01⟩ := cmp
  have ownA8 : mA.Own (N + 8) := by have := Mem.own_alloc_fresh (mE.endBlock (N + 2)) .«local» bool.width; simpa [nextE] using this
  obtain ⟨mB, hsB, ownB8, rdB8, -, nB, oB⟩ := store_own (off := 0) (ty := bool) (v := .int c) ownA8 (by
      show 0 + 1 ≤ (((mE.endBlock (N + 2)).alloc _).blocks (N + 8)).size
      rw [show N + 8 = (mE.endBlock (N + 2)).next by simp [nextE], size_fresh]; exact Nat.le_refl _) (by rcases c01 with h | h <;> rw [h] <;> rfl)
  have stepB : P.step orc { mem := mA, made := k, stack := [frA], status := .running } =
      { mem := mB, made := k, stack := [frA.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_ptrcmp (operand_var atA0 ownA0 rdA0) (operand_var atA1 ownA1 rdA1) hc)
      (write_var atA2 hsB))
  have stepC : P.step orc { mem := mB, made := k, stack := [frA.next], status := .running } =
      { mem := mB, made := k, stack := [frA.next.jump (if c = 0 then 2 else 1)], status := .running } :=
    step_branch rfl rfl rfl (int_var atA2.next ownB8 rdB8)
  have hrun : ∀ j, P.run orc (3 + j) (operator_Fn_3.call m [.ptr pb poff 0, .ptr ob ooff 0] k) =
      P.run orc j { mem := mB, made := k, stack := [frA.next.jump (if c = 0 then 2 else 1)], status := .running } := by
    intro j; rw [hcall, run_add, run_three, stepA, stepB, stepC]
  have bB : ∀ b, b < N → mB.blocks b = m.blocks b := fun b lt => (oB b (by omega)).trans (bA b lt)
  have confB : Confined N mB (fr.locals.set 2 mE.next) :=
    ((confE.live (x := 2) (by simp [fr, List.range']) _).of_alive (alive_store hsB))
  have ownB0 : mB.Own N := Mem.Own.of_block_eq (oB _ (by omega)) ownA0
  have rdB0 : mB.read (.ptr N 0 0) .ptr = some (.ptr pb poff 0) := by rw [read_of_block_eq (oB _ (by omega))]; exact rdA0
  by_cases same : Value.ptr pb poff 0 = Value.ptr ob ooff 0
  · -- Assigned from itself: `this` is returned, nothing written.
    have c0 : c = 0 := hc0.2 same
    subst c0
    have stepR : P.run orc 1 { mem := mB, made := k, stack := [frA.next.jump 2], status := .running } =
        { mem := mB.release (frA.next.jump 2), made := k, stack := [], status := .ret (some (.ptr pb poff 0)) } := by
      rw [run_one]; exact step_ret rfl rfl rfl (operand_var (atA0.next.jump 2) ownB0 rdB0)
    have e := hrun 1
    rw [show (if (0 : Int) = 0 then (2 : Nat) else 1) = 2 from rfl, stepR] at e
    refine ⟨4, .ret (some (.ptr pb poff 0)), by rw [e]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [e]
    have relF : ∀ b, b < N → (mB.release (frA.next.jump 2)).blocks b = m.blocks b := fun b lt => by
      rw [Mem.release_other _ _ (by rw [show (frA.next.jump 2).locals = frA.locals from rfl, locA]; simp; omega), bB b lt]
    refine ⟨rfl, ((freshE.endBlock _).alloc _ |>.store hsB).release _, Confined.release confB, fun _ => ?_,
      fun ne => absurd same ne⟩
    refine hp.of_block_eq fun b hb => ?_
    rcases hb with ⟨_, _, _, e', rfl⟩ | ⟨y, hb', hy, rd, rfl⟩
    · cases e'; exact relF _ plt
    · obtain ⟨hb3, rd3, hi⟩ := hp.value y hy
      rw [rd] at rd3; cases rd3
      exact relF _ (Nat.lt_of_not_le fun le => by have := fresh _ le; rw [hi.own.1] at this; cases this)
  · -- Assigned from another `Box`.
    have c1 : c = 1 := by rcases c01 with h | h; exact absurd (hc0.1 h) same; exact h
    subst c1
    have sp : Sep m (.ptr pb poff 0) (.ptr ob ooff 0) x xo := by
      rcases sep with e | e; exact absurd e same; exact e
    have objs := sp.1 pb poff 0 ob ooff 0 rfl rfl
    -- What the two `Box`es hold.
    obtain ⟨v, rv, vnone, vsome⟩ := ho.value_read
    obtain ⟨q, rq, aq⟩ := ho.memory
    rw [Value.shift] at rq
    have av : MemTy.ptr.admits v = true := by
      cases xo with
      | none => rw [vnone rfl]; rfl
      | some y => obtain ⟨hb, rfl, -⟩ := vsome y rfl; rfl
    have heapLt : ∀ {hb : Nat} {y : Int}, HeapInt m hb y → hb < N := fun hi =>
      Nat.lt_of_not_le fun le => by have := fresh _ le; rw [hi.own.1] at this; cases this
    have locs1 : (frA.next.jump 1).locals = [N, N + 1, N + 8, N + 3, N + 4, N + 5, N + 6, N + 7] := locA
    have nextB : mB.next = N + 9 := by rw [nB]; simp [mA, nextE]
    -- `live 3`, `live 4`, `&other.value_` into 4, `live 5`, `nullptr` into 5, `live 6`.
    let f1 := frA.next.jump 1
    let m1 := (mB.endBlock (N + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let f2 : Frame := { f1 with locals := f1.locals.set 3 mB.next }.next
    have s4 : P.step orc { mem := mB, made := k, stack := [f1], status := .running } =
        { mem := m1, made := k, stack := [f2], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by rw [locs1]; rfl) rfl)
    obtain ⟨own1n, size1n, n1, l1⟩ := live_facts mB (N + 3) MemTy.ptr.width
    have locs2 : f2.locals = [N, N + 1, N + 8, N + 9, N + 4, N + 5, N + 6, N + 7] := by
      show f1.locals.set 3 mB.next = _; rw [locs1, nextB]; rfl
    let m2 := (m1.endBlock (N + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let f3 : Frame := { f2 with locals := f2.locals.set 4 m1.next }.next
    have s5 : P.step orc { mem := m1, made := k, stack := [f2], status := .running } =
        { mem := m2, made := k, stack := [f3], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by rw [locs2]; rfl) rfl)
    obtain ⟨own2n, size2n, n2, l2⟩ := live_facts m1 (N + 4) MemTy.ptr.width
    have locs3 : f3.locals = [N, N + 1, N + 8, N + 9, N + 10, N + 5, N + 6, N + 7] := by
      show f2.locals.set 4 m1.next = _; rw [locs2, n1, nextB]; rfl
    have b2 : ∀ b, b < N + 2 → m2.blocks b = mB.blocks b := fun b lt => by
      rw [l2 b (by omega) (by rw [n1, nextB]; omega), l1 b (by omega) (by rw [nextB]; omega)]
    have own21 : m2.Own (N + 1) := Mem.Own.of_block_eq ((b2 _ (by omega)).trans (oB _ (by omega))) ownA1
    have rd21 : m2.read (.ptr (N + 1) 0 0) .ptr = some (.ptr ob ooff 0) := by
      rw [read_of_block_eq ((b2 _ (by omega)).trans (oB _ (by omega)))]; exact rdA1
    have bo2 : m2.blocks ob = m.blocks ob := (b2 _ (by omega)).trans (bB _ olt)
    have off0 : m2.offset (.ptr ob ooff 0) ((0 : Nat) : Int) 1 = .ok (.ptr ob ooff 0) := by
      simpa using offset_in (m := m2) (t := 0) 0 (by rw [bo2]; exact rooto.1) (by rw [bo2, rooto.2.1]; omega)
    have own210 : m2.Own (N + 10) := by rw [show N + 10 = m1.next by rw [n1, nextB]]; exact own2n
    obtain ⟨m3, hs3, own310, rd310, -, n3, o3⟩ := store_own (off := 0) (ty := .ptr) (v := .ptr ob ooff 0) own210
      (by rw [show N + 10 = m1.next by rw [n1, nextB], size2n]; exact Nat.le_refl _) rfl
    have s6 : P.step orc { mem := m2, made := k, stack := [f3], status := .running } =
        { mem := m3, made := k, stack := [f3.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset ⟨by rw [locs3]; rfl, rfl⟩ own21 rd21 off0)
        (write_var ⟨by rw [locs3]; rfl, rfl⟩ hs3))
    let m4 := (m3.endBlock (N + 5)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let f4 : Frame := { f3.next with locals := f3.next.locals.set 5 m3.next }.next
    have s7 : P.step orc { mem := m3, made := k, stack := [f3.next], status := .running } =
        { mem := m4, made := k, stack := [f4], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by rw [show f3.next.locals = f3.locals from rfl, locs3]; rfl) rfl)
    obtain ⟨own4n, size4n, n4, l4⟩ := live_facts m3 (N + 5) MemTy.ptr.width
    have next3 : m3.next = N + 11 := by rw [n3, n2, n1, nextB]
    obtain ⟨m5, hs5, own511, rd511, -, n5, o5⟩ := store_own (off := 0) (ty := .ptr) (v := .null) own4n
      (by rw [size4n]; exact Nat.le_refl _) rfl
    have locs4 : f4.locals = [N, N + 1, N + 8, N + 9, N + 10, N + 11, N + 6, N + 7] := by
      show f3.locals.set 5 m3.next = _; rw [locs3, next3]; rfl
    have s8 : P.step orc { mem := m4, made := k, stack := [f4], status := .running } =
        { mem := m5, made := k, stack := [f4.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_use operand_null) (write_var ⟨by rw [locs4, ← next3]; rfl, rfl⟩ hs5))
    let m6 := (m5.endBlock (N + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let f5 : Frame := { f4.next with locals := f4.next.locals.set 6 m5.next }.next
    have s9 : P.step orc { mem := m5, made := k, stack := [f4.next], status := .running } =
        { mem := m6, made := k, stack := [f5], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by rw [show f4.next.locals = f4.locals from rfl, locs4]; rfl) rfl)
    obtain ⟨own6n, size6n, n6, l6⟩ := live_facts m5 (N + 6) MemTy.ptr.width
    have next5 : m5.next = N + 12 := by rw [n5, n4, next3]
    have locs5 : f5.locals = [N, N + 1, N + 8, N + 9, N + 10, N + 11, N + 12, N + 7] := by
      show f4.locals.set 6 m5.next = _; rw [locs4, next5]; rfl
    -- Below `N`, nothing changed up to here.
    have b6 : ∀ b, b < N → m6.blocks b = m.blocks b := fun b lt => by
      rw [l6 b (by omega) (by omega), o5 b (by rw [next3]; omega), l4 b (by omega) (by rw [next3]; omega),
        o3 b (by omega), b2 b (by omega), bB b lt]
    have own610 : m6.Own (N + 10) := Mem.Own.of_block_eq ((l6 _ (by omega) (by omega)).trans ((o5 _ (by rw [next3]; omega)).trans
      (l4 _ (by omega) (by rw [next3]; omega)))) own310
    have rd610 : m6.read (.ptr (N + 10) 0 0) .ptr = some (.ptr ob ooff 0) := by
      rw [read_of_block_eq ((l6 _ (by omega) (by omega)).trans ((o5 _ (by rw [next3]; omega)).trans
        (l4 _ (by omega) (by rw [next3]; omega))))]; exact rd310
    have fresh6 : m6.Fresh :=
      ((((((((((freshE.endBlock _).alloc _).store hsB).endBlock _).alloc _).endBlock _).alloc _).store hs3).endBlock _
        |>.alloc _).store hs5 |>.endBlock _ |>.alloc _)
    -- `std::exchange(other.value_, nullptr)` into 6.
    have eval10 : m6.operands f5 [.copy (.var 4), .addr 5] = .ok (m6, [.ptr ob ooff 0, .ptr (N + 11) 0 0]) := by
      have ha : m6.operand f5 (.addr 5) = .ok (m6, .ptr (N + 11) 0 0) := by unfold Mem.operand; rw [locs5]; rfl
      simp only [Mem.operands, operand_var (⟨by rw [locs5]; rfl, rfl⟩ : f5.At 4 (N + 10) .ptr) own610 rd610, Res.ok_bind,
        ha, Res.pure_eq]
    obtain ⟨n7, r7, m7, hpost7, hafter7⟩ :=
      call_rule (o := orc) (s := { mem := m6, made := k, stack := [f5], status := .running })
        (exchange_correct P found_xx (.ptr ob ooff 0) v (.ptr (N + 11) 0 0)) rfl rfl rfl eval10 found_x
        ⟨fresh6, rfl, ⟨ob, ooff, on, rfl, Mem.Root.of_block_eq (b6 ob olt) rooto, by omega⟩,
          by rw [read_of_block_eq (b6 ob olt)]; exact rv, av, rfl⟩
    cases r7 with
    | trap => exact hpost7.elim
    | unwind e => exact hpost7.elim
    | ret rv7 =>
    obtain ⟨rfl, rn7, wr7⟩ := hpost7
    generalize hs7 : P.run orc n7 { mem := m6, made := k, stack := [f5], status := .running } = st7 at hafter7
    obtain ⟨sm7, k7, sstack7, sstatus7⟩ := st7
    obtain ⟨hm7, rfl, rfl⟩ := hafter7
    simp only at hm7
    subst sm7
    have K7 := wr7.keeps
    have next6 : m6.next = N + 13 := by rw [n6, next5]
    -- The value goes to 6, then to `value` (3); 5 ends.
    have own612 : m6.Own (N + 12) := by rw [show N + 12 = m5.next from next5.symm]; exact own6n
    have own712 : m7.Own (N + 12) := K7.own _ (by omega) own612
    have root612 : m6.Root (N + 12) 8 := by
      rw [show N + 12 = m5.next from next5.symm]
      have := own6n.root
      rw [size6n] at this
      exact this
    have root712 : m7.Root (N + 12) 8 := K7.root _ _ (by omega) root612
    obtain ⟨m8, hs8, own812, rd812, -, n8, o8⟩ := store_own (off := 0) (ty := .ptr) (v := v) own712
      (by rw [root712.2.1]; exact Nat.le_refl _) av
    have s11 : P.step orc { mem := m7, made := k7, stack := [f5], status := .ret (some v) } =
        { mem := m8, made := k7, stack := [f5.next], status := .running } :=
      step_resume_some rfl (write_var ⟨by rw [locs5]; rfl, rfl⟩ hs8)
    have e69 : m6.blocks (N + 9) = m1.blocks (N + 9) := by
      rw [l6 _ (by omega) (by omega), o5 _ (by rw [next3]; omega), l4 _ (by omega) (by rw [next3]; omega), o3 _ (by omega),
        l2 _ (by omega) (by rw [n1, nextB]; omega)]
    have own69 : m6.Own (N + 9) := by
      rw [show N + 9 = mB.next from nextB.symm] at e69 ⊢; exact Mem.Own.of_block_eq e69 own1n
    have root69 : m6.Root (N + 9) 8 := by
      have := own69.root
      rw [e69, show N + 9 = mB.next from nextB.symm, size1n] at this
      rw [show N + 9 = mB.next from nextB.symm]
      exact this
    have own89 : m8.Own (N + 9) := Mem.Own.of_block_eq (o8 _ (by omega)) (K7.own _ (by omega) own69)
    have size89 : (m8.blocks (N + 9)).size = 8 := by rw [o8 _ (by omega)]; exact (K7.root _ _ (by omega) root69).2.1
    obtain ⟨m9, hs9, own99, rd99, -, n9, o9⟩ := store_own (off := 0) (ty := .ptr) (v := v) own89
      (by rw [size89]; exact Nat.le_refl _) av
    have s12 : P.step orc { mem := m8, made := k7, stack := [f5.next], status := .running } =
        { mem := m9, made := k7, stack := [f5.next.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (operand_var ⟨by rw [show f5.next.locals = f5.locals from rfl, locs5]; rfl, rfl⟩ own812 rd812)
        (write_var ⟨by rw [show f5.next.locals = f5.locals from rfl, locs5]; rfl, rfl⟩ hs9))
    have s13 : P.step orc { mem := m9, made := k7, stack := [f5.next.next], status := .running } =
        { mem := m9.endBlock (N + 11), made := k7, stack := [f5.next.next.next], status := .running } :=
      step_stmt rfl (by simp) (by simp [Mem.exec, show f5.next.next.locals = f5.locals from rfl, locs5])
    -- `live 7` and `other.memory_` into it.
    let m10 := m9.endBlock (N + 11)
    let f6 : Frame := { f5.next.next.next with locals := f5.next.next.next.locals.set 7 m10.next }.next
    let m11 := (m10.endBlock (N + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have s14 : P.step orc { mem := m10, made := k7, stack := [f5.next.next.next], status := .running } =
        { mem := m11, made := k7, stack := [f6], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) (by
        rw [show f5.next.next.next.locals = f5.locals from rfl, locs5]; rfl) rfl)
    obtain ⟨own11n, size11n, n11, l11⟩ := live_facts m10 (N + 7) MemTy.ptr.width
    have next7 : N + 13 ≤ m7.next := by have := wr7.next; omega
    have next10 : m10.next = m7.next := by simp [m10, n9, n8]
    have locs6 : f6.locals = [N, N + 1, N + 8, N + 9, N + 10, N + 11, N + 12, m10.next] := by
      show f5.locals.set 7 m10.next = _; rw [locs5]; rfl
    have b11 : ∀ b, b ≠ N + 7 → b ≠ N + 9 → b ≠ N + 11 → b ≠ N + 12 → b ≠ m10.next → m11.blocks b = m7.blocks b :=
      fun b h7 h9 h11 h12 hn => by
        rw [l11 b h7 hn, Mem.endBlock_other _ h11, o9 b h9, o8 b h12]
    have own111 : m11.Own (N + 1) := Mem.Own.of_block_eq (b11 _ (by omega) (by omega) (by omega) (by omega) (by omega))
      (K7.own _ (by omega) (Mem.Own.of_block_eq ((l6 _ (by omega) (by omega)).trans ((o5 _ (by rw [next3]; omega)).trans
      ((l4 _ (by omega) (by rw [next3]; omega)).trans ((o3 _ (by omega)).trans (b2 _ (by omega)))))) (Mem.Own.of_block_eq (oB _ (by omega)) ownA1)))
    have rd111 : m11.read (.ptr (N + 1) 0 0) .ptr = some (.ptr ob ooff 0) := by
      rw [read_of_block_eq (b11 _ (by omega) (by omega) (by omega) (by omega) (by omega)),
        K7.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
        read_of_block_eq ((l6 _ (by omega) (by omega)).trans ((o5 _ (by rw [next3]; omega)).trans
          ((l4 _ (by omega) (by rw [next3]; omega)).trans (o3 _ (by omega)))))]
      exact rd21
    have bob11 : m11.blocks ob = m7.blocks ob := b11 _ (by omega) (by omega) (by omega) (by omega) (by omega)
    have rootO7 : m7.Root ob on := K7.root _ _ (by omega) (Mem.Root.of_block_eq (b6 ob olt) rooto)
    have rq7 : m7.read (.ptr ob (ooff + 8) 0) .ptr = some q := by
      rw [K7.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inr (Or.inr (Nat.le_refl _))),
        read_of_block_eq (b6 ob olt)]; exact rq
    obtain ⟨m11', op15, hl15, r15, nn15, c15, o15⟩ := operand_field (⟨by rw [locs6]; rfl, rfl⟩ : f6.At 1 (N + 1) .ptr)
      own111 rd111 (canRead_of_block_eq bob11 (rootO7.canRead ooff)) (by rw [read_of_block_eq bob11]; exact rq7)
    have own11' : m11'.Own m10.next := Mem.Own.of_block_eq (o15 _ (by omega)) own11n
    obtain ⟨m12, hs12, own12n, rd12n, -, n12, o12⟩ := store_own (off := 0) (ty := .ptr) (v := q) own11'
      (by rw [o15 _ (by omega), size11n]; exact Nat.le_refl _) aq
    have s15 : P.step orc { mem := m11, made := k7, stack := [f6], status := .running } =
        { mem := m12, made := k7, stack := [f6.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign op15 (write_var ⟨by rw [locs6]; rfl, rfl⟩ hs12))
    -- From `m7` to `m12`, below `N`, only loads.
    have K712 : Keeps N m7 m12 .null 0 :=
      ((Keeps.of_blocks fun b lt => b11 b (by omega) (by omega) (by omega) (by omega) (by omega)).trans
        (Keeps.of_load hl15)).trans (Keeps.of_blocks fun b lt => o12 b (by omega))
    -- `drop()`.
    have hpHeap : ∀ y hb, x = some y → m.read (.ptr pb poff 0) .ptr = some (.ptr hb 0 0) → HeapInt m hb y := by
      intro y hb hy rd
      obtain ⟨hb', rd', hi⟩ := hp.value y hy
      rw [rd] at rd'; cases rd'; exact hi
    have hp6 : BoxAt m6 (.ptr pb poff 0) bx x := hp.of_block_eq fun b hb => by
      rcases hb with ⟨_, _, _, e, rfl⟩ | ⟨y, hb', hy, rd, rfl⟩
      · cases e; exact b6 _ plt
      · exact b6 _ (heapLt (hpHeap y _ hy rd))
    have outP : ∀ off', (off' = poff ∨ off' = poff + 8) → Outside (.ptr ob ooff 0) 8 pb off' .ptr := by
      intro off' h _ _ _ e
      cases e
      rcases objs with e | e | e
      · exact Or.inl e
      · rcases h with rfl | rfl <;> exact Or.inr (Or.inl (by simp [MemTy.width]; omega))
      · rcases h with rfl | rfl <;> exact Or.inr (Or.inr (by omega))
    have hp7 : BoxAt m7 (.ptr pb poff 0) bx x := hp6.of_keeps K7
      (fun _ _ _ e => by cases e; exact ⟨by omega, outP _ (Or.inl rfl), outP _ (Or.inr rfl)⟩)
      (fun y hb hy rd => by
        rw [read_of_block_eq (b6 _ plt)] at rd
        have hi := hpHeap y hb hy rd
        exact ⟨by have := heapLt hi; omega, fun _ _ _ e => by cases e; exact hi.ne_root rooto fitso⟩)
    have hp12 : BoxAt m12 (.ptr pb poff 0) bx x := hp7.of_keeps K712
      (fun _ _ _ e => by cases e; exact ⟨plt, (fun _ _ _ e => by cases e), (fun _ _ _ e => by cases e)⟩)
      (fun y hb hy rd => by
        obtain ⟨hb', rd', hi⟩ := hp7.value y hy
        rw [rd] at rd'; cases rd'
        exact ⟨heapLt (hpHeap y hb hy (by
          rw [K7.read _ _ _ _ (by omega) (outP _ (Or.inl rfl)), read_of_block_eq (b6 _ plt)] at rd; exact rd)),
          fun _ _ _ e => by cases e⟩)
    have rp12 : m12.read (.ptr pb poff 0) .ptr = m.read (.ptr pb poff 0) .ptr := by
      rw [K712.read _ _ _ _ plt (fun _ _ _ e => by cases e), K7.read _ _ _ _ (by omega) (outP _ (Or.inl rfl)),
        read_of_block_eq (b6 _ plt)]
    have own120 : m12.Own N := Mem.Own.of_block_eq ((o12 _ (by omega)).trans ((o15 _ (by omega)).trans
      (b11 _ (by omega) (by omega) (by omega) (by omega) (by omega)))) (K7.own _ (by omega)
      (Mem.Own.of_block_eq ((l6 _ (by omega) (by omega)).trans ((o5 _ (by rw [next3]; omega)).trans
      ((l4 _ (by omega) (by rw [next3]; omega)).trans ((o3 _ (by omega)).trans (b2 _ (by omega)))))) ownB0))
    have rd120 : m12.read (.ptr N 0 0) .ptr = some (.ptr pb poff 0) := by
      rw [read_of_block_eq ((o12 _ (by omega)).trans ((o15 _ (by omega)).trans
        (b11 _ (by omega) (by omega) (by omega) (by omega) (by omega)))),
        K7.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
        read_of_block_eq ((l6 _ (by omega) (by omega)).trans ((o5 _ (by rw [next3]; omega)).trans
          ((l4 _ (by omega) (by rw [next3]; omega)).trans ((o3 _ (by omega)).trans (b2 _ (by omega))))))]
      exact rdB0
    have eval16 : m12.operands f6.next [.copy (.var 0)] = .ok (m12, [.ptr pb poff 0]) := by
      simp only [Mem.operands, operand_var (⟨by rw [show f6.next.locals = f6.locals from rfl, locs6]; rfl, rfl⟩ :
        f6.next.At 0 N .ptr) own120 rd120, Res.ok_bind, Res.pure_eq]
    have fresh12 : m12.Fresh := ((((wr7.fresh.store hs8).store hs9).endBlock _ |>.endBlock _ |>.alloc _).load hl15).store hs12
    obtain ⟨n16, r16, m13, hpost16, hafter16⟩ :=
      call_rule (o := orc) (s := { mem := m12, made := k7, stack := [f6.next], status := .running })
        (drop_correct P nf found_d found_dd found_f (.ptr pb poff 0) bx x) rfl rfl rfl eval16 found ⟨fresh12, rfl, hp12⟩
    cases r16 with
    | trap => exact hpost16.elim
    | unwind e => exact hpost16.elim
    | ret rv16 =>
    cases rv16 with
    | some _ => exact hpost16.elim
    | none =>
    obtain ⟨bx', hd, boxD, h8D, kbD, freedD, freshD, deadD⟩ := hpost16
    generalize hs16 : P.run orc n16 { mem := m12, made := k7, stack := [f6.next], status := .running } = st16 at hafter16
    obtain ⟨sm16, k16, sstack16, sstatus16⟩ := st16
    obtain ⟨hm16, rfl, rfl⟩ := hafter16
    simp only at hm16
    subst sm16
    have s17 : P.step orc { mem := m13, made := k16, stack := [f6.next], status := .ret none } =
        { mem := m13, made := k16, stack := [f6.next.next], status := .running } := step_resume rfl
    -- What goes in `drop`: `this`'s heap block, below `N`, neither `other`'s object nor its heap block.
    have goneLt : ∀ b, Gone m12 (.ptr pb poff 0) x b → ∃ y, x = some y ∧ HeapInt m b y := by
      intro b g
      obtain ⟨gx, rd⟩ := g
      rw [rp12] at rd
      cases x with
      | none => exact absurd rfl gx
      | some y => exact ⟨y, rfl, hpHeap y b rfl rd⟩
    have ngN : ∀ b, N ≤ b → ¬Gone m12 (.ptr pb poff 0) x b := fun b le g => by
      obtain ⟨y, -, hi⟩ := goneLt b g; have := heapLt hi; omega
    have ngO : ¬Gone m12 (.ptr pb poff 0) x ob := fun g => by
      obtain ⟨y, -, hi⟩ := goneLt ob g; exact hi.ne_root rooto fitso rfl
    have lt12 : N + 13 ≤ m12.next := by rw [n12, nn15, n11, next10]; omega
    have ap : ∀ b, b ≠ pb → Apart (.ptr pb poff 0) b := fun b ne _ _ _ e => by cases e; exact ne
    have outN : ∀ b off' ty, b ≠ pb → Outside (.ptr pb poff 0) 16 b off' ty := fun b off' ty ne _ _ _ e => by
      cases e; exact Or.inl ne
    have outO : ∀ off', (off' = ooff ∨ off' = ooff + 8) → Outside (.ptr pb poff 0) 16 ob off' .ptr := by
      intro off' h _ _ _ e
      cases e
      rcases objs with e | e | e
      · exact Or.inl (Ne.symm e)
      · rcases h with rfl | rfl <;> exact Or.inr (Or.inr (by omega))
      · rcases h with rfl | rfl <;> exact Or.inr (Or.inl (by simp [MemTy.width]; omega))
    -- `value_ = value`.
    have e129 : m12.blocks (N + 9) = m9.blocks (N + 9) := by
      rw [o12 _ (by omega), o15 _ (by omega), l11 _ (by omega) (by omega), Mem.endBlock_other _ (by omega)]
    have own139 : m13.Own (N + 9) := kbD.own _ (by omega) (ngN _ (by omega)) (Mem.Own.of_block_eq e129 own99)
    have rd139 : m13.read (.ptr (N + 9) 0 0) .ptr = some v := by
      rw [kbD.read _ _ _ _ (by omega) (ngN _ (by omega)) (outN _ _ _ (by omega)), read_of_block_eq e129]; exact rd99
    have own130 : m13.Own N := kbD.own _ (by omega) (ngN _ (by omega)) own120
    have rd130 : m13.read (.ptr N 0 0) .ptr = some (.ptr pb poff 0) := by
      rw [kbD.read _ _ _ _ (by omega) (ngN _ (by omega)) (outN _ _ _ (by omega))]; exact rd120
    obtain ⟨pb', poff', pn', hpe, rootD, fitsD⟩ := boxD.root
    cases hpe
    have offD0 : m13.offset (.ptr pb poff 0) ((0 : Nat) : Int) 1 = .ok (.ptr pb poff 0) := by
      simpa using offset_in (m := m13) (t := 0) 0 rootD.1 (by rw [rootD.2.1]; omega)
    obtain ⟨m14, hs14, w14, rd14, sz14, n14, o14⟩ := store_canWrite (Mem.Root.canWrite rootD poff) (ty := .ptr) (v := v)
      (by rw [rootD.2.1, ptr_width]; omega) av
    have locX : f6.next.next.locals = [N, N + 1, N + 8, N + 9, N + 10, N + 11, N + 12, m10.next] := locs6
    have atX0 : f6.next.next.At 0 N .ptr := ⟨by rw [locX]; rfl, rfl⟩
    have atX3 : f6.next.next.At 3 (N + 9) .ptr := ⟨by rw [locX]; rfl, rfl⟩
    have atX7 : f6.next.next.At 7 m10.next .ptr := ⟨by rw [locX]; rfl, rfl⟩
    have ex18 := exec_assign (rvalue_use (operand_var atX3 own139 rd139)) (write_at atX0 own130 rd130 offD0 hs14)
    have s18 : P.step orc { mem := m13, made := k16, stack := [f6.next.next], status := .running } =
        { mem := m14, made := k16, stack := [f6.next.next.next], status := .running } :=
      step_stmt rfl (by simp) ex18
    -- `memory_ = memory`.
    have lt10 : m10.next < m12.next := by rw [n12, nn15, n11]; omega
    have own13n : m13.Own m10.next := kbD.own _ lt10 (ngN _ (by rw [next10]; omega)) own12n
    have rd13n : m13.read (.ptr m10.next 0 0) .ptr = some q := by
      rw [kbD.read _ _ _ _ lt10 (ngN _ (by rw [next10]; omega)) (outN _ _ _ (by rw [next10]; omega))]
      exact rd12n
    have own14n : m14.Own m10.next := Mem.Own.of_block_eq (o14 _ (by rw [next10]; omega)) own13n
    have rd14n : m14.read (.ptr m10.next 0 0) .ptr = some q := by
      rw [read_of_block_eq (o14 _ (by rw [next10]; omega))]; exact rd13n
    have own140 : m14.Own N := Mem.Own.of_block_eq (o14 _ (by omega)) own130
    have rd140 : m14.read (.ptr N 0 0) .ptr = some (.ptr pb poff 0) := by
      rw [read_of_block_eq (o14 _ (by omega))]; exact rd130
    have offD8 : m14.offset (.ptr pb poff 0) ((8 : Nat) : Int) 1 = .ok (.ptr pb (poff + 8) 0) :=
      offset_in 8 w14.alive (by rw [sz14, rootD.2.1]; omega)
    obtain ⟨m15, hs15, w15, rd15, sz15, n15, o15'⟩ := store_canWrite (w14.move (poff + 8)) (ty := .ptr) (v := q)
      (by rw [sz14, rootD.2.1, ptr_width]; omega) aq
    have ex19 := exec_assign (rvalue_use (operand_var atX7.next own14n rd14n)) (write_at atX0.next own140 rd140 offD8 hs15)
    have s19 : P.step orc { mem := m14, made := k16, stack := [f6.next.next.next], status := .running } =
        { mem := m15, made := k16, stack := [f6.next.next.next.next], status := .running } :=
      step_stmt rfl (by simp) ex19
    have s20 : P.step orc { mem := m15, made := k16, stack := [f6.next.next.next.next], status := .running } =
        { mem := m15, made := k16, stack := [f6.next.next.next.next.jump 2], status := .running } := step_goto rfl rfl rfl
    have own150 : m15.Own N := Mem.Own.of_block_eq (o15' _ (by omega)) own140
    have rd150 : m15.read (.ptr N 0 0) .ptr = some (.ptr pb poff 0) := by
      rw [read_of_block_eq (o15' _ (by omega))]; exact rd140
    have s21 : P.step orc { mem := m15, made := k16, stack := [f6.next.next.next.next.jump 2], status := .running } =
        { mem := m15.release (f6.next.next.next.next.jump 2), made := k16, stack := [], status := .ret (some (.ptr pb poff 0)) } :=
      step_ret rfl rfl rfl (operand_var (atX0.next.next.jump 2) own150 rd150)
    have hrunF : P.run orc (3 + (6 + (n7 + (5 + (n16 + 5))))) (operator_Fn_3.call m [.ptr pb poff 0, .ptr ob ooff 0] k) =
        { mem := m15.release (f6.next.next.next.next.jump 2), made := k16, stack := [], status := .ret (some (.ptr pb poff 0)) } := by
      rw [hrun, show (if (1 : Int) = 0 then (2 : Nat) else 1) = 1 from rfl, run_add]
      have e6 : P.run orc 6 { mem := mB, made := k, stack := [f1], status := .running } =
          { mem := m6, made := k, stack := [f5], status := .running } := by
        show P.step orc (P.step orc (P.step orc (P.step orc (P.step orc (P.step orc _))))) = _
        rw [s4, s5, s6, s7, s8, s9]
      rw [e6, run_add, hs7, run_add]
      have e5 : P.run orc 5 { mem := m7, made := k7, stack := [f5], status := .ret (some v) } =
          { mem := m12, made := k7, stack := [f6.next], status := .running } := by
        show P.step orc (P.step orc (P.step orc (P.step orc (P.step orc _)))) = _
        rw [s11, s12, s13, s14, s15]
      rw [e5, run_add, hs16]
      show P.step orc (P.step orc (P.step orc (P.step orc (P.step orc _)))) = _
      rw [s17, s18, s19, s20, s21]
    refine ⟨_, .ret (some (.ptr pb poff 0)), by rw [hrunF]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrunF]
    -- The result.
    let fF := f6.next.next.next.next.jump 2
    have locF : fF.locals = [N, N + 1, N + 8, N + 9, N + 10, N + 11, N + 12, m10.next] := locs6
    have relF : ∀ b, b < N → (m15.release fF).blocks b = m15.blocks b := fun b lt =>
      Mem.release_other _ _ (by rw [locF]; simp; omega)
    have KS : Keeps N m13 m15 (.ptr pb poff 0) 16 :=
      (Keeps.of_store hs14 (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by rw [ptr_width]; omega⟩)
        ⟨_, _, _, rfl⟩).trans (Keeps.of_store hs15 (fun _ _ _ _ _ _ hp hq => by
          cases hp; cases hq; exact ⟨rfl, by omega, by rw [ptr_width]; omega⟩) ⟨_, _, _, rfl⟩)
    have KF : Keeps N m15 (m15.release fF) (.ptr pb poff 0) 16 := Keeps.of_blocks relF
    -- `other`'s object, through the run.
    have olt12 : ob < m12.next := by omega
    have rootO12 : m12.Root ob on := K712.root ob on olt rootO7
    have rootO13 : m13.Root ob on := kbD.root ob on olt12 ngO rootO12
    have rootO15 : m15.Root ob on := KS.root ob on olt rootO13
    have rootO : (m15.release fF).Root ob on := KF.root ob on olt rootO15
    have readO : ∀ off', (off' = ooff ∨ off' = ooff + 8) →
        (m15.release fF).read (.ptr ob off' 0) .ptr = m7.read (.ptr ob off' 0) .ptr := by
      intro off' h
      rw [KF.read _ _ _ _ olt (outO _ h), KS.read _ _ _ _ olt (outO _ h), kbD.read _ _ _ _ olt12 ngO (outO _ h),
        K712.read _ _ _ _ olt (fun _ _ _ e => by cases e)]
    -- The value `other` held.
    have heapO : ∀ y hb, xo = some y → v = .ptr hb 0 0 → HeapInt (m15.release fF) hb y := by
      intro y hb hy hv
      obtain ⟨hb', hvv, hi⟩ := vsome y hy
      rw [hv] at hvv; cases hvv
      have hlt := heapLt hi
      have nob : hb ≠ ob := hi.ne_root rooto fitso
      have npb : hb ≠ pb := hi.ne_root rootp fitsp
      have ng : ¬Gone m12 (.ptr pb poff 0) x hb := fun g => by
        obtain ⟨y', hx, hi'⟩ := goneLt hb g
        have g2 := g.2
        rw [rp12] at g2
        exact sp.2 y' y hb hb hx hy g2 (by rw [hv] at rv; exact rv) rfl
      exact ((((((hi.of_keeps (Keeps.of_blocks (p := .null) (n := 0) b6) hlt (fun _ _ _ e => by cases e)).of_keeps K7
        (by omega) (fun _ _ _ e => by cases e; exact nob)).of_keeps K712 hlt (fun _ _ _ e => by cases e)).of_keepsBut kbD
        (by omega) ng (ap _ npb)).of_keeps KS hlt (ap _ npb)).of_keeps KF hlt (ap _ npb))
    have rdP : (m15.release fF).read (.ptr pb poff 0) .ptr = some v := by
      rw [read_of_block_eq (relF pb plt), read_store_disjoint hs15 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; exact Or.inl (by rw [ptr_width]; omega))]
      exact rd14
    have fresh15 : m15.Fresh := (freshD.store hs14).store hs15
    refine ⟨rfl, fresh15.release _, ?_, fun e => absurd e same, fun _ => ?_⟩
    rotate_left
    refine ⟨{ value := bo.value }, { value := none }, ?_, ⟨ho.rep, ⟨pb, poff, pn', rfl, ?_, fitsD⟩, ⟨q, ?_, aq⟩,
        fun y hy => ?_, fun hx => ?_⟩, ⟨rfl, ⟨ob, ooff, on, rfl, rootO, fitso⟩, ⟨q, ?_, aq⟩, (fun _ e => by cases e),
        fun _ => ?_⟩, fun hb g => ?_⟩
    · unfold TbcDs.BoxM.moveFrom; rw [hd]; rfl
    · exact KF.root _ _ plt (KS.root _ _ plt rootD)
    · rw [Value.shift, read_of_block_eq (relF pb plt)]; exact rd15
    · obtain ⟨hb, hv, -⟩ := vsome y hy
      exact ⟨hb, by rw [rdP, hv], heapO y hb hy hv⟩
    · rw [rdP, vnone hx]
    · rw [Value.shift, readO _ (Or.inr rfl)]; exact rq7
    · rw [readO _ (Or.inl rfl)]; exact rn7
    · have g12 : Gone m12 (.ptr pb poff 0) x hb := ⟨g.1, by rw [rp12]; exact g.2⟩
      obtain ⟨y, -, hi⟩ := goneLt hb g12
      have npb : hb ≠ pb := hi.ne_root rootp fitsp
      rw [relF hb (heapLt hi), o15' _ npb, o14 _ npb]
      exact freedD hb g12
    · -- Nothing from `N` on alive but `drop`'s and the call's own, which ended.
      have cL : Confined N m6 (((((fr.locals.set 2 mE.next).set 3 mB.next).set 4 m1.next).set 5 m3.next).set 6 m5.next) :=
        ((((((confB.live (x := 3) (by simp [fr, List.range']) _).live (x := 4) (by simp [fr, List.range']) _).of_alive
          (alive_store hs3)).live (x := 5) (by simp [fr, List.range']) _).of_alive (alive_store hs5)).live (x := 6)
          (by simp [fr, List.range']) _)
      have c7 := cL.call K7 wr7.dead
      have c12 := ((((((c7.of_alive (alive_store hs8)).of_alive (alive_store hs9)).endBlock (N + 11)).live (x := 7)
        (by simp [fr, List.range']) _).of_alive (alive_load hl15)).of_alive (alive_store hs12))
      have c13 : Confined N m13 _ := fun b le al => by
        by_cases lt : b < m12.next
        · cases e : (m12.blocks b).alive with
          | true => exact c12 b le e
          | false => rw [kbD.dead b lt e] at al; cases al
        · rw [deadD b (by omega)] at al; cases al
      exact ((c13.of_alive (alive_store hs14)).of_alive (alive_store hs15)).release

/-! ## The lowered units as a program -/

/-- The functions of the lowered units find one another by name, and define neither `malloc` nor
`free`: the hypotheses of the theorems above hold of `program`. -/
theorem program_finds :
    program.find "malloc" = none ∧ program.find "free" = none ∧
      program.find allocateFn_2.name = some allocateFn_2 ∧ program.find allocateBytesFn.name = some allocateBytesFn ∧
      program.find construct_atFn.name = some construct_atFn ∧ program.find BoxFn_3.name = some BoxFn_3 ∧
      program.find destroy_atFn.name = some destroy_atFn ∧ program.find __destroy_atFn.name = some __destroy_atFn ∧
      program.find deallocateFn_2.name = some deallocateFn_2 ∧ program.find dropFn.name = some dropFn := by
  decide +kernel

theorem makeBox_program (r q z : Value) (y : Int) : Triple program makeBoxFn (MakePre r q z y) (MakePost r q y) :=
  have h := program_finds
  makeBox_correct program h.1 h.2.2.1 h.2.2.2.1 h.2.2.2.2.1 h.2.2.2.2.2.1 r q z y

theorem get_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program getFn_2 (GetPre p bx x) (GetPost p bx) :=
  get_correct program p bx x

theorem dtor_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program _BoxFn (DropPre p bx x) (DtorPost p bx x) :=
  have h := program_finds
  dtor_correct program h.2.1 h.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2 p bx x

theorem drop_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program dropFn (DropPre p bx x) (DropPost p bx x) :=
  have h := program_finds
  drop_correct program h.2.1 h.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.1 p bx x

theorem reset_program (p : Value) (bx : TbcDs.BoxM Int) (x : Option Int) :
    Triple program resetFn_2 (DropPre p bx x) (DropPost p bx x) :=
  have h := program_finds
  reset_correct program h.2.1 h.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2 p bx x

theorem program_finds_exchange :
    program.find exchangeFn.name = some exchangeFn ∧ program.find __exchangeFn.name = some __exchangeFn := by
  decide +kernel

theorem moveAssign_program (p o : Value) (bx bo : TbcDs.BoxM Int) (x xo : Option Int) :
    Triple program operator_Fn_3 (MovePre p o bx bo x xo) (MovePost p o bx bo x xo) :=
  have h := program_finds
  have h' := program_finds_exchange
  moveAssign_correct program h.2.1 h'.1 h'.2 h.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2
    p o bx bo x xo

/-- `makeBox` never reaches undefined behavior, at any fuel. -/
theorem makeBox_not_ub {r q z : Value} {y : Int} {m : Mem} {vs : List Value} (h : MakePre r q z y m vs)
    (orc : Oracle) (k : Nat) : ∀ n, (program.run orc n (makeBoxFn.call m vs k)).status ≠ .ub :=
  (makeBox_program r q z y).no_ub orc k h

/-- Under an oracle that gives every allocation, `makeBox` returns: its 4 bytes are within `PTRDIFF_MAX`. -/
theorem makeBox_grants (r q z : Value) (y : Int) {o : Oracle} (hg : Grants o) {m : Mem} {vs : List Value} (k : Nat)
    (h : MakePre r q z y m vs) : ∃ n w, (program.run o n (makeBoxFn.call m vs k)).Ends (.ret w) := by
  have f := program_finds
  obtain ⟨n, res, e, p, gr⟩ := makeBox_oracle program f.1 f.2.2.1 f.2.2.2.1 f.2.2.2.2.1 f.2.2.2.2.2.1 r q z y o m vs k h
  match res, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hg x)

end TbcHeap.Lowered.BoxInt
