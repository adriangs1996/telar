import TbcHeap.MapGrow

/-!
# `ds::Map<int, int, SystemAllocator, KeyBits>` over its lowered program

What the triples of `MapLocate.lean`, `MapUpdate.lean`, `MapLife.lean` and `MapGrow.lean` give of a
run of the lowered `program`: from a `Map` that `MapAt` holds, no lookup, insertion, removal or
destruction reaches undefined behavior, at any fuel, whatever `malloc` does.
-/

namespace TbcHeap.Lowered.MapInt

open TbcCore (Res Tag IntTy)

/-- A lookup never reaches undefined behavior. -/
theorem find_not_ub {pb off g : Nat} {st : MapState} {k : Int} (hk : IntOk k) {m : Mem} {vs : List Value}
    (h : MapPre pb off g st [.int k] m vs) (orc : Oracle) (n : Nat) :
    ∀ j, (program.run orc j (findFn.call m vs n)).status ≠ .ub :=
  (find_correct pb off g st k hk).no_ub orc n h

theorem contains_not_ub {pb off g : Nat} {st : MapState} {k : Int} (hk : IntOk k) {m : Mem} {vs : List Value}
    (h : MapPre pb off g st [.int k] m vs) (orc : Oracle) (n : Nat) :
    ∀ j, (program.run orc j (containsFn.call m vs n)).status ≠ .ub :=
  (contains_correct pb off g st k hk).no_ub orc n h

/-- An insertion never reaches undefined behavior, growing or not. -/
theorem insert_not_ub {pb off g : Nat} {st : MapState} {k v : Int} {m : Mem} {vs : List Value}
    (h : InsertAnyPre pb off g st k v m vs) (orc : Oracle) (n : Nat) :
    ∀ j, (program.run orc j (insertFn.call m vs n)).status ≠ .ub :=
  (insert_correct pb off g st k v).no_ub orc n h

theorem remove_not_ub {r : Value} {pb off g : Nat} {st : MapState} {k : Int} {m : Mem} {vs : List Value}
    (h : RemovePre r pb off g st k m vs) (orc : Oracle) (n : Nat) :
    ∀ j, (program.run orc j (removeFn.call m vs n)).status ≠ .ub :=
  (remove_correct r pb off g st k).no_ub orc n h

theorem dtor_not_ub {pb off g : Nat} {st : MapState} {m : Mem} {vs : List Value}
    (h : MapPre pb off g st [] m vs) (orc : Oracle) (n : Nat) :
    ∀ j, (program.run orc j (_MapFn.call m vs n)).status ≠ .ub :=
  (dtor_correct pb off g st).no_ub orc n h

end TbcHeap.Lowered.MapInt
