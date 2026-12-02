import TbcHeap.StringLib
import TbcHeap.StringView
import TbcHeap.StringRead
import TbcHeap.StringWrite
import TbcHeap.StringGrow
import TbcHeap.StringPush

/-!
# The lowered `ds::String<SystemAllocator>` against `TbcDs.String`

The triples of `StringLib.lean`, `StringView.lean`, `StringRead.lean`, `StringWrite.lean`,
`StringGrow.lean` and `StringPush.lean` take their callees' triples as hypotheses; this file discharges
them over the generated `program` of `TbcHeap/Lowered/DsInt.lean`, which the test `tbc.heap` keeps equal
to the lowering of the current code. The public members it states: the constructor `String(memory)`,
`size`, `capacity`, `empty`, `data`, `view`, `reserve`, `push` and the destructor. `reserve` and `push`
reach the inline→heap transition through `reallocate`, and specify what `TbcDs` cannot: `malloc`'s null
unwinds `std::bad_alloc` with the `String` as it was and nothing allocated.
-/

namespace TbcHeap.Lowered.StringInt

open TbcHeap.Lowered.DsInt

/-! ## The functions the members reach are the program's, and the externals are not -/

theorem nf_malloc : program.find "malloc" = none := by decide +kernel
theorem nf_free : program.find "free" = none := by decide +kernel
theorem nf_memcpy : program.find "memcpy" = none := by decide +kernel
theorem found_allocateFn_2 : program.find allocateFn_2.name = some allocateFn_2 := by decide +kernel
theorem found_allocateBytesFn : program.find allocateBytesFn.name = some allocateBytesFn := by decide +kernel
theorem found_deallocateFn_2 : program.find deallocateFn_2.name = some deallocateFn_2 := by decide +kernel
theorem found_spanFn_6 : program.find spanFn_9.name = some spanFn_9 := by decide +kernel
theorem found_spanFn_4 : program.find spanFn_6.name = some spanFn_6 := by decide +kernel
theorem found_sizeFn_7 : program.find sizeFn_9.name = some sizeFn_9 := by decide +kernel
theorem found_sizeFn_6 : program.find sizeFn_8.name = some sizeFn_8 := by decide +kernel
theorem found_operator__Fn_7 : program.find operator__Fn_10.name = some operator__Fn_10 := by decide +kernel
theorem found_operator__Fn_6 : program.find operator__Fn_9.name = some operator__Fn_9 := by decide +kernel
theorem found_viewFn_3 : program.find viewFn_3.name = some viewFn_3 := by decide +kernel
theorem found_viewMutFn_3 : program.find viewMutFn_3.name = some viewMutFn_3 := by decide +kernel
theorem found_operator__Fn_5 : program.find operator__Fn_7.name = some operator__Fn_7 := by decide +kernel
theorem found_atMutFn_3 : program.find atMutFn_3.name = some atMutFn_3 := by decide +kernel
theorem found_dataFn_8 : program.find dataFn_8.name = some dataFn_8 := by decide +kernel
theorem found_dataFn_4 : program.find dataFn_4.name = some dataFn_4 := by decide +kernel
theorem found_rawFn_2 : program.find rawFn_2.name = some rawFn_2 := by decide +kernel
theorem found_toAddressRawFn_3 : program.find __to_addressFn_3.name = some __to_addressFn_3 := by decide +kernel
theorem found_to_addressFn_3 : program.find to_addressFn_3.name = some to_addressFn_3 := by decide +kernel
theorem found_basic_string_viewFn : program.find basic_string_viewFn.name = some basic_string_viewFn := by decide +kernel
theorem found_reserveFn_2 : program.find reserveFn_2.name = some reserveFn_2 := by decide +kernel
theorem found_pushFn_2 : program.find pushFn_2.name = some pushFn_2 := by decide +kernel
theorem found_basic_string_viewFn_2 : program.find basic_string_viewFn_2.name = some basic_string_viewFn_2 := by decide +kernel
theorem found_sizeFn_4 : program.find sizeFn_4.name = some sizeFn_4 := by decide +kernel
theorem found_dataFn_6 : program.find dataFn_5.name = some dataFn_5 := by decide +kernel
theorem found_emptyFn_4 : program.find emptyFn_4.name = some emptyFn_4 := by decide +kernel
theorem found_spanFn_5 : program.find spanFn_7.name = some spanFn_7 := by decide +kernel
theorem found_spanOverFn_3 : program.find spanOverFn_3.name = some spanOverFn_3 := by decide +kernel
theorem found_sizeFn_5 : program.find sizeFn_7.name = some sizeFn_7 := by decide +kernel
theorem found_operator__Fn_3 : program.find operator__Fn_5.name = some operator__Fn_5 := by decide +kernel
theorem found_tagFn : program.find tagFn.name = some tagFn := by decide +kernel
theorem found_onHeapFn : program.find onHeapFn.name = some onHeapFn := by decide +kernel
theorem found_sizeFn_2 : program.find sizeFn_2.name = some sizeFn_2 := by decide +kernel
theorem found_capacityFn_2 : program.find capacityFn_2.name = some capacityFn_2 := by decide +kernel
theorem found_storageOfFn : program.find storageOfFn.name = some storageOfFn := by decide +kernel
theorem found_setInlineSizeFn : program.find setInlineSizeFn.name = some setInlineSizeFn := by decide +kernel
theorem found_releaseFn_2 : program.find releaseFn_2.name = some releaseFn_2 := by decide +kernel
theorem found_roundedCapacityFn : program.find roundedCapacityFn.name = some roundedCapacityFn := by decide +kernel
theorem found_viewFn_2 : program.find viewFn_2.name = some viewFn_2 := by decide +kernel
theorem found_reallocateFn_2 : program.find reallocateFn_2.name = some reallocateFn_2 := by decide +kernel
theorem found_grownCapacityFn_2 : program.find grownCapacityFn_2.name = some grownCapacityFn_2 := by decide +kernel

/-! ## The library's functions -/

theorem arrIndex_program (b o : Nat) (tg : TbcCore.Tag) (i : Nat) :
    Triple program operator__Fn_7 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i) :=
  arrIndex_correct program found_viewFn_3 found_spanFn_6 found_operator__Fn_7 found_sizeFn_7 b o tg i

theorem arrAtMut_program (b o : Nat) (tg : TbcCore.Tag) (i : Nat) :
    Triple program atMutFn_3 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i) :=
  arrAtMut_correct program found_viewMutFn_3 found_spanFn_4 found_operator__Fn_6 found_sizeFn_6 b o tg i

theorem arrData_program (a : Value) : Triple program dataFn_4 (ArrDataPre a) (ArrDataPost a) :=
  arrData_correct program found_dataFn_8 a

theorem spanOver_program (r p : Value) (n : Nat) :
    Triple program spanOverFn_3 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  spanOver_correct program found_spanFn_5 found_to_addressFn_3 found_toAddressRawFn_3 r p n

theorem spanIndex_program (r : Value) (b o : Nat) (tg : TbcCore.Tag) (n i : Nat) :
    Triple program operator__Fn_5 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i) :=
  spanIndex_correct program found_sizeFn_5 r b o tg n i

/-! ## The `String`'s own -/

theorem tag_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program tagFn (StrPre pb off s t []) (TagPost pb off s t) :=
  tag_correct program found_operator__Fn_5 arrIndex_program pb off s t

theorem onHeap_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t) :=
  onHeap_correct program found_tagFn found_operator__Fn_5 arrIndex_program pb off s t

theorem size_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t) :=
  size_correct program found_onHeapFn found_tagFn found_operator__Fn_5 arrIndex_program pb off s t

theorem capacity_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program capacityFn_2 (StrPre pb off s t []) (CapacityPost pb off s t) :=
  capacity_correct program found_onHeapFn found_tagFn found_operator__Fn_5 arrIndex_program pb off s t

theorem empty_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program emptyFn_2 (StrPre pb off s t []) (EmptyPost pb off s t) :=
  empty_correct program found_sizeFn_2 found_onHeapFn found_tagFn found_operator__Fn_5 arrIndex_program pb off s t

theorem data_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program dataFn_2 (StrPre pb off s t []) (DataPost pb off s t) :=
  data_correct program found_onHeapFn found_dataFn_4 arrData_program found_tagFn found_operator__Fn_5 arrIndex_program
    pb off s t

theorem view_program (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t) :=
  view_correct program found_onHeapFn found_basic_string_viewFn (viewCtor_correct program) found_dataFn_4
    arrData_program found_tagFn found_operator__Fn_5 arrIndex_program r pb off s t

theorem storageOf_program (r : Value) (pb off hb cap : Nat) :
    Triple program storageOfFn (StoragePre r pb off hb cap) (StoragePost r hb cap) :=
  storageOf_correct program found_spanOverFn_3 spanOver_program r pb off hb cap

theorem setInline_program (pb off n : Nat) :
    Triple program setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n) :=
  setInline_correct program found_atMutFn_3 arrAtMut_program pb off n

theorem ctor_program (pb off : Nat) (q : Value) : Triple program StringFn (CtorPre pb off q) (CtorPost pb off q) :=
  ctor_correct program found_setInlineSizeFn found_atMutFn_3 arrAtMut_program pb off q

theorem release_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off) :=
  release_correct program nf_free found_onHeapFn found_deallocateFn_2 onHeap_program pb off s t

theorem dtor_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program _StringFn (StrPre pb off s t []) (DtorPost pb off) :=
  dtor_correct program nf_free found_onHeapFn found_deallocateFn_2 found_releaseFn_2 onHeap_program pb off s t

theorem rounded_program (c : Nat) : Triple program roundedCapacityFn (RoundedPre c) (RoundedPost c) :=
  rounded_correct program c

theorem grown_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (a : Nat) :
    Triple program grownCapacityFn_2 (GrownPre pb off s t a) (GrownPost pb off s t a) :=
  grown_correct program found_sizeFn_2 found_capacityFn_2 found_roundedCapacityFn size_program capacity_program
    pb off s t a

theorem nf_memmove : program.find "memmove" = none := by decide +kernel

theorem reallocate_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (cap : Nat) (p : Value) (x : List Char) :
    Triple program reallocateFn_2 (ReallocPre pb off s t cap p x) (ReallocPost pb off s t cap x) :=
  reallocate_correct program nf_malloc nf_memcpy nf_memmove found_allocateFn_2 found_allocateBytesFn found_viewFn_2
    found_sizeFn_4 found_emptyFn_4 found_dataFn_6 found_rawFn_2 found_releaseFn_2 view_program
    (viewSize_correct program) (viewEmpty_correct program) (viewData_correct program) (rawChar_correct program)
    release_program pb off s t cap p x

/-! ## The public members -/

theorem reallocate_program_oracle (pb off : Nat) (s : TbcDs.Str) (t : List Char) (cap : Nat) (p : Value)
    (x : List Char) :
    TripleO program reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r) :=
  reallocate_oracle program nf_malloc nf_memcpy nf_memmove found_allocateFn_2 found_allocateBytesFn found_viewFn_2
    found_sizeFn_4 found_emptyFn_4 found_dataFn_6 found_rawFn_2 found_releaseFn_2 view_program
    (viewSize_correct program) (viewEmpty_correct program) (viewData_correct program) (rawChar_correct program)
    release_program pb off s t cap p x

theorem reserve_program_oracle (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) :
    TripleO program reserveFn_2 (ReservePre pb off s t c)
      (fun o m vs r m' => ReservePost pb off s t c m vs r m' ∧ (s.reserve maximum c ≠ .trap → Granted o r)) :=
  reserve_oracle program nf_malloc nf_memcpy nf_memmove found_allocateFn_2 found_allocateBytesFn found_viewFn_2
    found_sizeFn_4 found_emptyFn_4 found_dataFn_6 found_rawFn_2 found_releaseFn_2 found_capacityFn_2
    found_roundedCapacityFn found_basic_string_viewFn_2 found_reallocateFn_2 view_program
    (viewSize_correct program) (viewEmpty_correct program) (viewData_correct program) (rawChar_correct program)
    release_program capacity_program rounded_program (viewNull_correct program) pb off s t c

theorem reserve_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) :
    Triple program reserveFn_2 (ReservePre pb off s t c) (ReservePost pb off s t c) :=
  (reserve_program_oracle pb off s t c).triple fun _ _ _ _ _ h => h.1

theorem push_program_oracle (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Char) :
    TripleO program pushFn_2 (PushPre pb off s t c)
      (fun o m vs r m' => PushPost pb off s t c m vs r m' ∧ (s.push maximum c ≠ .trap → Granted o r)) :=
  push_oracle program found_onHeapFn found_tagFn found_storageOfFn found_operator__Fn_3 found_atMutFn_3
    found_setInlineSizeFn found_grownCapacityFn_2 found_basic_string_viewFn found_reallocateFn_2 onHeap_program
    tag_program storageOf_program spanIndex_program arrAtMut_program setInline_program grown_program
    (viewCtor_correct program) reallocate_program_oracle pb off s t c

theorem push_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Char) :
    Triple program pushFn_2 (PushPre pb off s t c) (PushPost pb off s t c) :=
  (push_program_oracle pb off s t c).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `reserve(count)` returns where `TbcDs`'s `reserve` does not
trap: its `std::bad_alloc` needs `malloc`'s null. -/
theorem reserve_grants (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) {o : Oracle} (hg : Grants o)
    (ok : s.reserve maximum c ≠ .trap) {m : Mem} {vs : List Value} (k : Nat) (h : ReservePre pb off s t c m vs) :
    ∃ n w, (program.run o n (reserveFn_2.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := reserve_program_oracle pb off s t c o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr ok hg x)

/-- Under an oracle that gives every allocation, `push(c)` returns where `TbcDs`'s `push` does not trap. -/
theorem push_grants (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Char) {o : Oracle} (hg : Grants o)
    (ok : s.push maximum c ≠ .trap) {m : Mem} {vs : List Value} (k : Nat) (h : PushPre pb off s t c m vs) :
    ∃ n w, (program.run o n (pushFn_2.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := push_program_oracle pb off s t c o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr ok hg x)

/-- `push` never reaches undefined behavior, at any fuel. -/
theorem push_not_ub {pb off : Nat} {s : TbcDs.Str} {t : List Char} {c : Char} {m : Mem} {vs : List Value}
    (h : PushPre pb off s t c m vs) (orc : Oracle) (k : Nat) : ∀ n, (program.run orc n (pushFn_2.call m vs k)).status ≠ .ub :=
  (push_program pb off s t c).no_ub orc k h

/-- `reserve` never reaches undefined behavior, at any fuel. -/
theorem reserve_not_ub {pb off : Nat} {s : TbcDs.Str} {t : List Char} {c : Nat} {m : Mem} {vs : List Value}
    (h : ReservePre pb off s t c m vs) (orc : Oracle) (k : Nat) :
    ∀ n, (program.run orc n (reserveFn_2.call m vs k)).status ≠ .ub :=
  (reserve_program pb off s t c).no_ub orc k h

end TbcHeap.Lowered.StringInt
