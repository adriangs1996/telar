import TbcHeap.MapLeaf

/-!
# `Group`'s words, and what they say of the control bytes

A group of 8 control bytes read as a little-endian `uint64_t` (`wordOf`), and what `Group::match`,
`matchEmpty`, `matchEmptyOrRemoved`, `first` and `lastFromEnd` compute of it, proven of the bits: the
top bit of byte `r` of `match` is set for every full slot whose byte is the tag and only for full slots;
`matchEmpty` and `matchEmptyOrRemoved` set it for exactly the empty slots and exactly the free ones;
`first` is the lowest such `r`, `lastFromEnd` counts from the highest; `m & (m - 1)` clears the lowest.
Then the lowered `Group` functions, `readWord` and `load` against them.
-/

namespace TbcHeap.Lowered.MapInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8)
open TbcDs (Ctrl)

/-! ## Words as bytes and bits -/

/-- Eight bytes, little endian, laid out as `word8` lays them. -/
def bitsBytes (f : Nat → Nat) : Nat :=
  f 0 + 256 * (f 1 + 256 * (f 2 + 256 * (f 3 + 256 * (f 4 + 256 * (f 5 + 256 * (f 6 + 256 * f 7))))))

theorem bitsBytes_lt {f : Nat → Nat} (hf : ∀ r < 8, f r < 256) : bitsBytes f < 2 ^ 64 := by
  have := hf 0 (by decide); have := hf 1 (by decide); have := hf 2 (by decide); have := hf 3 (by decide)
  have := hf 4 (by decide); have := hf 5 (by decide); have := hf 6 (by decide); have := hf 7 (by decide)
  unfold bitsBytes; omega

theorem bitsBytes_byte {f : Nat → Nat} (hf : ∀ r < 8, f r < 256) {r : Nat} (hr : r < 8) :
    bitsBytes f / 2 ^ (8 * r) % 256 = f r := by
  have := hf 0 (by decide); have := hf 1 (by decide); have := hf 2 (by decide); have := hf 3 (by decide)
  have := hf 4 (by decide); have := hf 5 (by decide); have := hf 6 (by decide); have := hf 7 (by decide)
  unfold bitsBytes
  match r, hr with
  | 0, _ => omega
  | 1, _ => omega
  | 2, _ => omega
  | 3, _ => omega
  | 4, _ => omega
  | 5, _ => omega
  | 6, _ => omega
  | 7, _ => omega

/-- Bit `j` of byte `r` of the word is bit `j` of the byte. -/
theorem bitsBytes_testBit {f : Nat → Nat} (hf : ∀ r < 8, f r < 256) {r j : Nat} (hr : r < 8) (hj : j < 8) :
    (bitsBytes f).testBit (8 * r + j) = (f r).testBit j := by
  rw [show 8 * r + j = j + 8 * r by omega, ← Nat.testBit_div_two_pow, ← bitsBytes_byte hf hr,
    show (256 : Nat) = 2 ^ 8 from rfl, Nat.testBit_mod_two_pow]
  simp [hj]

theorem bits_testBit_ge {x i : Nat} (hx : x < 2 ^ 64) (hi : 64 ≤ i) : x.testBit i = false :=
  Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le hx (Nat.pow_le_pow_right (by decide) hi))

theorem word8_bytes (x : Nat → Int) : word8 x = bitsBytes fun r => (x r % 256).toNat := rfl

theorem maskOf_bytes (p : Nat → Bool) : maskOf p = bitsBytes fun r => if p r then 128 else 0 := by
  unfold maskOf bitsBytes
  rw [show List.range 8 = [0, 1, 2, 3, 4, 5, 6, 7] from rfl]
  simp only [List.foldr]
  generalize p 0 = b0; generalize p 1 = b1; generalize p 2 = b2; generalize p 3 = b3
  generalize p 4 = b4; generalize p 5 = b5; generalize p 6 = b6; generalize p 7 = b7
  revert b0 b1 b2 b3 b4 b5 b6 b7
  decide

private theorem mask_byte_lt (p : Nat → Bool) : ∀ r < 8, (if p r then 128 else 0) < 256 := fun r _ => by
  split <;> decide

theorem word8_lt (x : Nat → Int) : word8 x < 2 ^ 64 := by
  rw [word8_bytes]; exact bitsBytes_lt fun r _ => by omega

theorem maskOf_lt (p : Nat → Bool) : maskOf p < 2 ^ 64 := by
  rw [maskOf_bytes]; exact bitsBytes_lt (mask_byte_lt p)

/-- The bits of `maskOf p`: the top bit of each byte `r` that `p` holds of. -/
theorem bits_testBit_maskOf (p : Nat → Bool) (i : Nat) :
    (maskOf p).testBit i = (decide (i < 64) && decide (i % 8 = 7) && p (i / 8)) := by
  by_cases hi : i < 64
  · obtain ⟨r, j, hr, hj, rfl⟩ : ∃ r j, r < 8 ∧ j < 8 ∧ i = 8 * r + j := ⟨i / 8, i % 8, by omega, by omega, by omega⟩
    rw [maskOf_bytes, bitsBytes_testBit (mask_byte_lt p) hr hj, show (8 * r + j) % 8 = j by omega,
      show (8 * r + j) / 8 = r by omega]
    simp only [hi, decide_true, Bool.true_and]
    clear hi
    cases p r
    · simp
    · simp only [↓reduceIte, Bool.and_true]; revert j; decide
  · rw [bits_testBit_ge (maskOf_lt p) (by omega)]; simp [hi]

theorem bits_maskOf_top (p : Nat → Bool) {r : Nat} (hr : r < 8) : (maskOf p).testBit (8 * r + 7) = p r := by
  rw [bits_testBit_maskOf]
  simp [show 8 * r + 7 < 64 by omega, show (8 * r + 7) % 8 = 7 by omega, show (8 * r + 7) / 8 = r by omega]

theorem bits_maskOf_congr {p q : Nat → Bool} (h : ∀ r < 8, p r = q r) : maskOf p = maskOf q :=
  Nat.eq_of_testBit_eq fun i => by
    rw [bits_testBit_maskOf, bits_testBit_maskOf]
    by_cases hi : i < 64
    · rw [h _ (by omega)]
    · simp [hi]

theorem maskOf_eq_zero (p : Nat → Bool) : maskOf p = 0 ↔ ∀ r < 8, p r = false := by
  constructor
  · intro h r hr
    have := bits_maskOf_top p hr
    rw [h] at this
    simpa using this.symm
  · intro h
    rw [bits_maskOf_congr (q := fun _ => false) h]
    decide

theorem bits_testBit_highBits (i : Nat) : highBits.testBit i = (decide (i < 64) && decide (i % 8 = 7)) := by
  by_cases hi : i < 64
  · revert i; unfold highBits; decide
  · rw [bits_testBit_ge (by decide) (by omega)]; simp [hi]

/-- A word masked with `highBits` is the mask of its bytes' top bits. -/
theorem bits_and_highBits (y : Nat) : y &&& highBits = maskOf fun r => y.testBit (8 * r + 7) :=
  Nat.eq_of_testBit_eq fun i => by
    rw [Nat.testBit_and, bits_testBit_highBits, bits_testBit_maskOf]
    by_cases h : i < 64 ∧ i % 8 = 7
    · rw [show 8 * (i / 8) + 7 = i by omega]; simp [h.1, h.2]
    · have : (decide (i < 64) && decide (i % 8 = 7)) = false := by
        by_cases h1 : i < 64 <;> simp [h1] <;> omega
      rw [this]; simp

theorem bits_testBit_ones {i : Nat} (hi : i < 64) : ones.testBit i = true := by
  unfold ones; rw [Nat.testBit_two_pow_sub_one]; simp [hi]

/-! ## Control bytes as bits -/

theorem bits_ctrl_lt (c : Ctrl) : ctrlBits c < 256 := by unfold ctrlBits; omega

theorem bits_ctrl_full {b : Nat} (hb : b < 128) : ctrlBits (.full b) = b := by
  simp only [ctrlBits, ctrlByte]; omega

theorem bits_wordOf_testBit (c : Nat → Ctrl) {r j : Nat} (hr : r < 8) (hj : j < 8) :
    (wordOf c).testBit (8 * r + j) = (ctrlBits (c r)).testBit j :=
  bitsBytes_testBit (fun r _ => bits_ctrl_lt (c r)) hr hj

theorem wordOf_lt (c : Nat → Ctrl) : wordOf c < 2 ^ 64 := word8_lt _

/-- The top bit of a control byte is set exactly when the slot is not full. -/
theorem bits_ctrl_top (c : Ctrl) (hc : ∀ b, c = .full b → b < 128) : (ctrlBits c).testBit 7 = !c.isFull := by
  cases c with
  | full b => rw [bits_ctrl_full (hc b rfl)]; exact Nat.testBit_lt_two_pow (hc b rfl)
  | _ => decide

theorem bits_mul_shift {w k i : Nat} (hi : i < 64) (hk : k ≤ i) :
    (w * 2 ^ k % 2 ^ 64).testBit i = w.testBit (i - k) := by
  rw [Nat.testBit_mod_two_pow, Nat.testBit_mul_two_pow]; simp [hi, hk]

theorem matchEmptyW_wordOf (c : Nat → Ctrl) (hc : ∀ r < 8, ∀ b, c r = .full b → b < 128) :
    matchEmptyW (wordOf c) = maskOf fun r => c r == .empty := by
  unfold matchEmptyW
  rw [bits_and_highBits]
  refine bits_maskOf_congr fun r hr => ?_
  rw [Nat.testBit_and, Nat.testBit_xor, bits_testBit_ones (by omega), show (64 : Nat) = 2 ^ 6 from rfl,
    bits_mul_shift (by omega) (by omega), show 8 * r + 7 - 6 = 8 * r + 1 by omega,
    bits_wordOf_testBit c hr (by decide), bits_wordOf_testBit c hr (by decide)]
  have := hc r hr
  revert this
  cases c r with
  | full b => intro h; rw [bits_ctrl_full (h b rfl), Nat.testBit_lt_two_pow (h b rfl)]; rfl
  | _ => intro _; decide

theorem matchFreeW_wordOf (c : Nat → Ctrl) (hc : ∀ r < 8, ∀ b, c r = .full b → b < 128) :
    matchFreeW (wordOf c) = maskOf fun r => (c r).isFree := by
  unfold matchFreeW
  rw [bits_and_highBits]
  refine bits_maskOf_congr fun r hr => ?_
  rw [Nat.testBit_and, Nat.testBit_xor, bits_testBit_ones (by omega), show (128 : Nat) = 2 ^ 7 from rfl,
    bits_mul_shift (by omega) (by omega), show 8 * r + 7 - 7 = 8 * r + 0 by omega,
    bits_wordOf_testBit c hr (by decide), bits_wordOf_testBit c hr (by decide)]
  have := hc r hr
  revert this
  cases c r with
  | full b => intro h; rw [bits_ctrl_full (h b rfl), Nat.testBit_lt_two_pow (h b rfl)]; rfl
  | _ => intro _; decide

/-- The borrow chain of `d - lowBits` sets the top bit of a byte of `d` that is 0. -/
theorem bits_borrow {d r : Nat} (hd : d < 2 ^ 64) (hr : r < 8) (h0 : d / 2 ^ (8 * r) % 256 = 0) :
    ((d + 2 ^ 64 - lowBits) % 2 ^ 64).testBit (8 * r + 7) = true := by
  rw [Nat.testBit_eq_decide_div_mod_eq]
  unfold lowBits
  simp only [decide_eq_true_eq]
  match r, hr with
  | 0, _ => omega
  | 1, _ => omega
  | 2, _ => omega
  | 3, _ => omega
  | 4, _ => omega
  | 5, _ => omega
  | 6, _ => omega
  | 7, _ => omega

theorem bits_lowBits_mul {t : Nat} (ht : t < 256) : lowBits * t % 2 ^ 64 = bitsBytes fun _ => t := by
  have : lowBits * t = bitsBytes fun _ => t := by unfold lowBits bitsBytes; dsimp only; omega
  rw [this]; exact Nat.mod_eq_of_lt (bitsBytes_lt fun _ _ => ht)

theorem matchW_wordOf (c : Nat → Ctrl) (hc : ∀ r < 8, ∀ b, c r = .full b → b < 128) (t : Nat) (ht : t < 128) :
    ∃ p : Nat → Bool, matchW (wordOf c) t = maskOf p ∧ (∀ r < 8, p r = true → (c r).isFull = true) ∧
      ∀ r < 8, c r = .full t → p r = true := by
  have hL := bits_lowBits_mul (t := t) (by omega)
  have hLt : (bitsBytes fun _ => t) < 2 ^ 64 := bitsBytes_lt fun _ _ => by omega
  have hdl : wordOf c ^^^ (lowBits * t % 2 ^ 64) < 2 ^ 64 := Nat.xor_lt_two_pow (wordOf_lt c) (by rw [hL]; exact hLt)
  -- bit `j` of byte `r` of `d`
  have hd : ∀ r < 8, ∀ j < 8, (wordOf c ^^^ (lowBits * t % 2 ^ 64)).testBit (8 * r + j) =
      ((ctrlBits (c r)).testBit j ^^ t.testBit j) := fun r hr j hj => by
    rw [Nat.testBit_xor, bits_wordOf_testBit c hr hj, hL, bitsBytes_testBit (fun _ _ => by omega) hr hj]
  unfold matchW
  simp only
  rw [bits_and_highBits]
  refine ⟨_, rfl, fun r hr hp => ?_, fun r hr hf => ?_⟩
  · rw [Nat.testBit_and, Nat.testBit_xor, bits_testBit_ones (by omega), hd r hr 7 (by decide),
      bits_ctrl_top (c r) (hc r hr), Nat.testBit_lt_two_pow (show t < 2 ^ 7 by omega)] at hp
    cases h : (c r).isFull
    · rw [h] at hp; simp at hp
    · rfl
  · rw [Nat.testBit_and, Nat.testBit_xor, bits_testBit_ones (by omega), hd r hr 7 (by decide), hf,
      bits_ctrl_full ht, Bool.xor_self]
    have z : (wordOf c ^^^ (lowBits * t % 2 ^ 64)) / 2 ^ (8 * r) % 256 = 0 := by
      refine Nat.eq_of_testBit_eq fun j => ?_
      rw [show (256 : Nat) = 2 ^ 8 from rfl, Nat.testBit_mod_two_pow, Nat.testBit_div_two_pow]
      by_cases hj : j < 8
      · rw [show j + 8 * r = 8 * r + j by omega, hd r hr j hj, hf, bits_ctrl_full ht, Bool.xor_self]; simp
      · simp [hj]
    rw [bits_borrow hdl hr z]; rfl

/-! ## The lowest and the highest bit -/

/-- `trailingZeros w x` is the lowest set bit of `x` when one is below `w`. -/
theorem bits_trailingZeros : ∀ (w x : Nat), (∃ k < w, x.testBit k = true) →
    trailingZeros w x < w ∧ x.testBit (trailingZeros w x) = true ∧ ∀ i < trailingZeros w x, x.testBit i = false
  | 0, _, ⟨_, hk, _⟩ => absurd hk (Nat.not_lt_zero _)
  | w + 1, x, ⟨k, hk, hx⟩ => by
    unfold trailingZeros
    by_cases h : x % 2 = 1
    · rw [ite_eq_left h]
      exact ⟨by omega, by rw [Nat.testBit_zero]; simp [h], fun i hi => absurd hi (Nat.not_lt_zero _)⟩
    · rw [ite_eq_right h]
      have k0 : k ≠ 0 := fun e => by subst e; rw [Nat.testBit_zero] at hx; simp [h] at hx
      obtain ⟨lt, ht, lo⟩ := bits_trailingZeros w (x / 2) ⟨k - 1, by omega, by
        rw [Nat.testBit_div_two, show k - 1 + 1 = k by omega]; exact hx⟩
      refine ⟨by omega, by rw [← Nat.testBit_div_two]; exact ht, fun i hi => ?_⟩
      cases i with
      | zero => rw [Nat.testBit_zero]; simp [h]
      | succ i => rw [← Nat.testBit_div_two]; exact lo i (by omega)

/-- `x &&& (x - 1)` clears the lowest set bit of `x`. -/
theorem bits_clear_lowest {x T : Nat} (hT : x.testBit T = true) (lo : ∀ i < T, x.testBit i = false) (i : Nat) :
    (x &&& (x - 1)).testBit i = (x.testBit i && i != T) := by
  have hm : x % 2 ^ (T + 1) = 2 ^ T := Nat.eq_of_testBit_eq fun j => by
    rw [Nat.testBit_mod_two_pow, Nat.testBit_two_pow]
    by_cases h1 : j < T
    · rw [lo j h1]; simp; omega
    · by_cases h2 : j = T
      · subst h2; simp [hT]
      · have a : ¬ j < T + 1 := by omega
        have b : T ≠ j := by omega
        simp [a, b]
  have hx : x = 2 ^ (T + 1) * (x / 2 ^ (T + 1)) + 2 ^ T := by rw [← hm, Nat.div_add_mod]
  have hp : 1 ≤ 2 ^ T := Nat.one_le_two_pow
  have hx1 : x - 1 = 2 ^ (T + 1) * (x / 2 ^ (T + 1)) + (2 ^ T - 1) := by omega
  generalize x / 2 ^ (T + 1) = A at hx hx1
  have l1 : 2 ^ T < 2 ^ (T + 1) := Nat.pow_lt_pow_right (by decide) (by omega)
  rw [hx1, hx, Nat.testBit_and, Nat.testBit_two_pow_mul_add _ l1, Nat.testBit_two_pow_mul_add _ (by omega)]
  split
  · rw [Nat.testBit_two_pow, Nat.testBit_two_pow_sub_one]
    by_cases h : T = i <;> simp [h] <;> omega
  · have : i ≠ T := by omega
    simp [this]

theorem bits_maskOf_ne {p : Nat → Bool} (h : ∃ r < 8, p r = true) : ∃ k < 64, (maskOf p).testBit k = true := by
  obtain ⟨r, hr, hp⟩ := h
  exact ⟨8 * r + 7, by omega, by rw [bits_maskOf_top p hr, hp]⟩

theorem bits_maskOf_pos {p : Nat → Bool} (h : ∃ r < 8, p r = true) : maskOf p ≠ 0 := fun e => by
  obtain ⟨k, -, hk⟩ := bits_maskOf_ne h
  rw [e, Nat.zero_testBit] at hk; cases hk

/-- A set bit of `maskOf p` is the top bit of a byte `p` holds of. -/
theorem bits_maskOf_set {p : Nat → Bool} {k : Nat} (h : (maskOf p).testBit k = true) :
    k < 64 ∧ k % 8 = 7 ∧ p (k / 8) = true := by
  rw [bits_testBit_maskOf] at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  exact ⟨h.1.1, h.1.2, h.2⟩

theorem firstW_maskOf (p : Nat → Bool) (h : ∃ r < 8, p r = true) :
    firstW (maskOf p) < 8 ∧ p (firstW (maskOf p)) = true ∧ ∀ r < firstW (maskOf p), p r = false := by
  obtain ⟨lt, ht, lo⟩ := bits_trailingZeros 64 (maskOf p) (bits_maskOf_ne h)
  obtain ⟨-, h7, hp⟩ := bits_maskOf_set ht
  unfold firstW
  rw [ite_eq_right (bits_maskOf_pos h)]
  refine ⟨by omega, hp, fun r hr => ?_⟩
  rw [← bits_maskOf_top p (show r < 8 by omega)]
  exact lo _ (by omega)

theorem lastFromEndW_maskOf (p : Nat → Bool) (h : ∃ r < 8, p r = true) :
    lastFromEndW (maskOf p) < 8 ∧ p (7 - lastFromEndW (maskOf p)) = true ∧
      ∀ r < 8, 7 - lastFromEndW (maskOf p) < r → p r = false := by
  have ne := bits_maskOf_pos h
  have ht := Nat.testBit_log2 ne
  have hi : maskOf p < 2 ^ ((maskOf p).log2 + 1) := Nat.lt_log2_self
  obtain ⟨lt, h7, hp⟩ := bits_maskOf_set ht
  unfold lastFromEndW
  rw [ite_eq_right ne]
  generalize (maskOf p).log2 = L at *
  rw [show 7 - (64 - (L + 1)) / 8 = L / 8 by omega]
  refine ⟨by omega, hp, fun r hr hlt => ?_⟩
  rw [← bits_maskOf_top p hr]
  exact Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le hi (Nat.pow_le_pow_right (by decide) (by omega)))

theorem maskOf_clear (p : Nat → Bool) (h : ∃ r < 8, p r = true) :
    maskOf p &&& (maskOf p - 1) = maskOf fun r => p r && r != firstW (maskOf p) := by
  obtain ⟨lt, ht, lo⟩ := bits_trailingZeros 64 (maskOf p) (bits_maskOf_ne h)
  obtain ⟨-, h7, -⟩ := bits_maskOf_set ht
  have hf : firstW (maskOf p) = trailingZeros 64 (maskOf p) / 8 := by unfold firstW; rw [ite_eq_right (bits_maskOf_pos h)]
  rw [hf]
  generalize trailingZeros 64 (maskOf p) = T at *
  refine Nat.eq_of_testBit_eq fun i => ?_
  rw [bits_clear_lowest ht lo, bits_testBit_maskOf, bits_testBit_maskOf]
  by_cases hi : i < 64 ∧ i % 8 = 7
  · simp only [hi.1, hi.2, decide_true, Bool.true_and]
    have : (i != T) = (i / 8 != T / 8) := by
      rw [Bool.eq_iff_iff]; simp only [bne_iff_ne, ne_eq]; omega
    rw [this]
  · have : (decide (i < 64) && decide (i % 8 = 7)) = false := by
      by_cases h1 : i < 64 <;> simp [h1] <;> omega
    rw [this]; simp

/-! ## Runs, step by step

As `StringRead.lean`'s: a frame entered from `M` that changes nothing below `M.next`. -/

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-- A run from `s` reaches `s'`. -/
def BitsReach (P : Program) (o : Oracle) (s s' : State) : Prop := ∃ n, P.run o n s = s'

theorem BitsReach.one {P : Program} {o : Oracle} {s s' : State} (h : P.step o s = s') : BitsReach P o s s' := ⟨1, h⟩

theorem BitsReach.trans {P : Program} {o : Oracle} {s s' s'' : State} (h : BitsReach P o s s')
    (h' : BitsReach P o s' s'') : BitsReach P o s s'' := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨b, hb⟩ := h'
  exact ⟨a + b, by rw [run_add, ha, hb]⟩

theorem BitsReach.done {P : Program} {o : Oracle} {s s' : State} {r : Outcome} {post : Outcome → Mem → Prop}
    (h : BitsReach P o s s') (e : s'.Ends r) (hp : post r s'.mem) :
    ∃ n r, (P.run o n s).Ends r ∧ post r (P.run o n s).mem := by
  obtain ⟨n, hn⟩ := h
  exact ⟨n, r, by rw [hn]; exact e, by rw [hn]; exact hp⟩

/-- A frame entered from `M`, at `m`, its locals `l`: `Inv`, and every block below `M.next` as it was. -/
structure BitsFr (M m : Mem) (l : List Nat) : Prop where
  inv : Inv [] (fun _ => False) M m l
  low : ∀ b, b < M.next → m.blocks b = M.blocks b

theorem BitsFr.enter {f : Func} {vs : List Value} {M : Mem} (fresh : M.Fresh) :
    BitsFr M (M.allocLocals f.locals vs).1 (entry f M).locals :=
  ⟨Inv.enter fresh, fun _ lt => enter_low lt⟩

/-- `live x`: a fresh block for `x`; the other locals as they were. -/
theorem bits_live_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {fr : Frame} {x b0 : Nat} {ty : MemTy}
    (F : BitsFr M m fr.locals) (hs : fr.stmt? = some (.live x)) (h0 : fr.locals[x]? = some b0)
    (ht : fr.func.locals[x]? = some (.val ty)) :
    ∃ m', P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m', made := k, stack := [{ fr with locals := fr.locals.set x m.next }.next], status := .running } ∧
      BitsFr M m' ({ fr with locals := fr.locals.set x m.next }.next).locals ∧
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
theorem bits_assign_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {l : List Nat} {fr : Frame} {x b : Nat}
    {ty : MemTy} {rv : Rvalue} {v : Value} (F : BitsFr M m l) (S : Slot m fr x b ty) (hb : M.next ≤ b)
    (hs : fr.stmt? = some (.assign (.var x) rv)) (hr : m.rvalue fr rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m', made := k, stack := [fr.next], status := .running } ∧
      BitsFr M m' l ∧ Val m' fr.next x b ty v ∧ m'.next = m.next ∧
      (∀ x' b' ty' v', b' ≠ b → Val m fr x' b' ty' v' → Val m' fr.next x' b' ty' v') ∧
      (∀ x' b' ty', b' ≠ b → Slot m fr x' b' ty' → Slot m' fr.next x' b' ty') := by
  obtain ⟨m', hw, v', o', n', f', a'⟩ := S.store adm
  exact ⟨m', step_stmt hs (fun _ _ _ h => by cases h) (exec_assign hr hw),
    ⟨F.inv.local_ (fun b' lt => o' b' (by omega)) (f' F.inv.fresh) a' (by omega),
      fun b' lt => by rw [o' b' (by omega)]; exact F.low b' lt⟩,
    v'.next, n', fun _ _ _ _ ne w => (w.of_block_eq (o' _ ne)).next, fun _ _ _ ne w => (w.of_block_eq (o' _ ne)).next⟩

/-- Back from a call that changed nothing below it, its value into `x`. -/
theorem bits_resume_step {P : Program} {o : Oracle} {k : Nat} {M m m' : Mem} {l : List Nat} {fr : Frame}
    {x b : Nat} {ty : MemTy} {g : String} {args : List Operand} {v : Value} (F : BitsFr M m l) (u : Untouched m m')
    (S : Slot m fr x b ty) (blt : b < m.next) (hb : M.next ≤ b)
    (hs : fr.stmt? = some (.call (some (.var x)) g args)) (adm : ty.admits v = true) :
    ∃ m'', P.step o { mem := m', made := k, stack := [fr], status := .ret (some v) } =
        { mem := m'', made := k, stack := [fr.next], status := .running } ∧
      BitsFr M m'' l ∧ Val m'' fr.next x b ty v ∧ m.next ≤ m''.next ∧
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

/-- A call of a function that returns `v` and changes nothing below it. -/
theorem bits_call_ret {P : Program} {o : Oracle} {k : Nat} {m : Mem} {fr : Frame} {dest : Option Place} {g : String}
    {args : List Operand} {f : Func} {vs : List Value} {pre : Mem → List Value → Prop} {v : Value}
    (spec : Triple P f pre (RetPost v)) (hs : fr.stmt? = some (.call dest g args)) (ev : m.operands fr args = .ok (m, vs))
    (found : P.find g = some f) (hp : pre m vs) :
    ∃ m' k', Untouched m m' ∧ BitsReach P o { mem := m, made := k, stack := [fr], status := .running }
      { mem := m', made := k', stack := [fr], status := .ret (some v) } := by
  obtain ⟨n, r, m', hq, ha⟩ := call_rule (o := o) (s := { mem := m, made := k, stack := [fr], status := .running })
    spec rfl rfl hs ev found hp
  cases r with
  | ret rv =>
    cases rv with
    | none => exact hq.elim
    | some w =>
      obtain ⟨k', e⟩ := ha.ret_ex
      obtain ⟨rfl, u⟩ := hq
      exact ⟨m', k', u, n, e⟩
  | trap => exact hq.elim
  | unwind _ => exact hq.elim

theorem bits_ret_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {fr : Frame} {x b : Nat} {ty : MemTy}
    {v : Value} (F : BitsFr M m fr.locals) (hv : Val m fr x b ty v) (ht : fr.term? = some (.ret (some (.copy (.var x))))) :
    P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m.release fr, made := k, stack := [], status := .ret (some v) } ∧ Untouched M (m.release fr) :=
  ⟨step_ret' ht hv.operand, Untouched.release F.low F.inv.fresh F.inv.next F.inv.conf F.inv.above⟩

theorem bits_operands_nil {m : Mem} {fr : Frame} : m.operands fr [] = .ok (m, []) := rfl

theorem bits_operands_cons {m : Mem} {fr : Frame} {a : Operand} {as : List Operand} {v : Value} {vs : List Value}
    (ha : m.operand fr a = .ok (m, v)) (hs : m.operands fr as = .ok (m, vs)) :
    m.operands fr (a :: as) = .ok (m, v :: vs) := by
  simp only [Mem.operands, ha, hs, Res.ok_bind, Res.pure_eq]

/-! ## `uint64_t` arithmetic -/

theorem bits_wrap64 {a : Nat} (ha : a < 2 ^ 64) : (⟨64, false⟩ : IntTy).wrap a = a := by
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false]
  exact Int.emod_eq_of_lt (by omega) (by omega)

theorem bits_bitsOf64 {a : Nat} (ha : a < 2 ^ 64) : (⟨64, false⟩ : IntTy).bitsOf a = a := by
  simp only [IntTy.bitsOf]
  rw [Int.emod_eq_of_lt (by omega) (by omega)]
  simp

theorem bits_holds64 {a : Nat} (ha : a < 2 ^ 64) : (u64 : MemTy).admits (.int a) = true := by
  simp [MemTy.admits, TbcCore.IntTy.holds]; omega

theorem bits_mul64 {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .mul ⟨64, false⟩ a b = .ok ((a * b % 2 ^ 64 : Nat) : Int) := by
  simp only [TbcCore.BinOp.eval, bits_wrap64 ha, bits_wrap64 hb]
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false]
  congr 1 <;> omega

theorem bits_sub64 {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .sub ⟨64, false⟩ a b = .ok (((a + 2 ^ 64 - b) % 2 ^ 64 : Nat) : Int) := by
  simp only [TbcCore.BinOp.eval, bits_wrap64 ha, bits_wrap64 hb]
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false]
  congr 1 <;> omega

theorem bits_bitop64 (op : BitOp) {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    BitOp.eval op ⟨64, false⟩ a b = ((match op with | .and => a &&& b | .or => a ||| b | .xor => a ^^^ b : Nat) : Int) := by
  have lt : (match op with | .and => a &&& b | .or => a ||| b | .xor => a ^^^ b : Nat) < 2 ^ 64 := by
    cases op
    · exact Nat.and_lt_two_pow _ hb
    · exact Nat.or_lt_two_pow ha hb
    · exact Nat.xor_lt_two_pow ha hb
  rw [← bits_wrap64 lt]
  simp only [BitOp.eval, bits_bitsOf64 ha, bits_bitsOf64 hb]
  cases op <;> rfl

theorem bits_minus_one : (⟨64, false⟩ : IntTy).bitsOf (-1) = ones := by
  simp [IntTy.bitsOf, ones]

theorem bits_xor_ones {a : Nat} (ha : a < 2 ^ 64) : BitOp.eval .xor ⟨64, false⟩ a (-1) = ((ones ^^^ a : Nat) : Int) := by
  have lt : ones ^^^ a < 2 ^ 64 := Nat.xor_lt_two_pow (by decide) ha
  rw [← bits_wrap64 lt]
  simp only [BitOp.eval, bits_bitsOf64 ha, bits_minus_one]
  exact congrArg (fun n : Nat => (⟨64, false⟩ : IntTy).wrap (n : Int)) (Nat.xor_comm a ones)

theorem bits_shl64 {a n : Nat} (ha : a < 2 ^ 64) (hn : n < 64) :
    ShiftOp.eval .shl ⟨64, false⟩ a n = .ok ((a * 2 ^ n % 2 ^ 64 : Nat) : Int) := by
  simp only [ShiftOp.eval, show (0 : Int) ≤ n by omega, show (n : Int) < (64 : Nat) by omega, and_self, ite_true,
    bits_bitsOf64 ha, Int.toNat_natCast]
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false]
  congr 1 <;> omega

theorem bits_shr64 {a n : Nat} (ha : a < 2 ^ 64) (hn : n < 64) :
    ShiftOp.eval .shr ⟨64, false⟩ a n = .ok ((a / 2 ^ n : Nat) : Int) := by
  simp only [ShiftOp.eval, show (0 : Int) ≤ n by omega, show (n : Int) < (64 : Nat) by omega, and_self, ite_true,
    bits_bitsOf64 ha, Int.toNat_natCast]
  rw [show ((a : Int) / 2 ^ n) = ((a / 2 ^ n : Nat) : Int) by rw [Int.natCast_ediv, Int.natCast_pow]; rfl,
    bits_wrap64 (Nat.lt_of_le_of_lt (Nat.div_le_self _ _) ha)]


/-! ## `Group::match` -/

set_option maxHeartbeats 1600000 in
theorem match_correct (w t : Nat) : Triple program matchFn (MatchPre w t) (RetPost (.int (matchW w t))) := by
  intro orc m vs k ⟨fresh, hvs, hw, ht⟩
  subst hvs
  have acc : matchFn.accepts [.int w, .int t] = true := by
    simp [Func.accepts, matchFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals matchFn.locals [.int w, .int t]).1
  let fr := entry matchFn m
  have nE : mE.next = N + 10 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int w) := enter_param rfl rfl
  have v1 : Val mE fr 1 (N + 1) (.int ⟨8, false⟩) (.int t) := enter_param rfl rfl
  have F0 : BitsFr m mE fr.locals := BitsFr.enter fresh
  have hL : lowBits < 2 ^ 64 := by decide
  -- `live 2`, `live 3`; `t` as `uint64_t` into 3.
  obtain ⟨m1, st1, F1, s2, e1, T1, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 2)
    (b0 := N + 2) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have v1a := T1 1 _ _ _ (by decide) (by omega) (by omega) v1
  obtain ⟨m2, st2, F2, s3, e2, T2, U2⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr1) (x := 3)
    (b0 := N + 3) F1 rfl rfl rfl
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 3 m1.next }.next
  have v0b := T2 0 _ _ _ (by decide) (by omega) (by omega) v0a
  have v1b := T2 1 _ _ _ (by decide) (by omega) (by omega) v1a
  have s2b := U2 2 _ _ (by decide) (by omega) (by omega) s2
  obtain ⟨m3, st3, F3, v3, e3, T3, U3⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr2)
    (v := .int (t : Nat)) F2 s3 (by omega) rfl (rvalue_cast_eq v1b.int (bits_wrap64 (by omega))) (bits_holds64 (by omega))
  have v0c := T3 0 _ _ _ (by omega) v0b
  have s2c := U3 2 _ _ (by omega) s2b
  -- `live 4`; `low_bits * t` into it.
  let fr3 := fr2.next
  obtain ⟨m4, st4, F4, s4, e4, T4, U4⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr3) (x := 4)
    (b0 := N + 4) F3 rfl rfl rfl
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 4 m3.next }.next
  have v0d := T4 0 _ _ _ (by decide) (by omega) (by omega) v0c
  have v3d := T4 3 _ _ _ (by decide) (by omega) (by omega) v3
  have s2d := U4 2 _ _ (by decide) (by omega) (by omega) s2c
  obtain ⟨m5, st5, F5, v4, e5, T5, U5⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr4)
    (v := .int ((lowBits * t % 2 ^ 64 : Nat) : Int)) F4 s4 (by omega) rfl
    (rvalue_binop' (int_const _) v3d.int (bits_mul64 hL (by omega))) (bits_holds64 (Nat.mod_lt _ (by decide)))
  have v0e := T5 0 _ _ _ (by omega) v0d
  have s2e := U5 2 _ _ (by omega) s2d
  -- `live 5`; `word ^ (low_bits * t)` into it, then into 2.
  let fr5 := fr4.next
  obtain ⟨m6, st6, F6, s5, e6, T6, U6⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr5) (x := 5)
    (b0 := N + 5) F5 rfl rfl rfl
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 5 m5.next }.next
  have v0f := T6 0 _ _ _ (by decide) (by omega) (by omega) v0e
  have v4f := T6 4 _ _ _ (by decide) (by omega) (by omega) v4
  have s2f := U6 2 _ _ (by decide) (by omega) (by omega) s2e
  let d := w ^^^ (lowBits * t % 2 ^ 64)
  have hd : d < 2 ^ 64 := Nat.xor_lt_two_pow hw (Nat.mod_lt _ (by decide))
  obtain ⟨m7, st7, F7, v5, e7, -, U7⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr6)
    (v := .int (d : Int)) F6 s5 (by omega) rfl
    (by rw [rvalue_bitop' v0f.int v4f.int, bits_bitop64 .xor hw (Nat.mod_lt _ (by decide))]) (bits_holds64 hd)
  have s2g := U7 2 _ _ (by omega) s2f
  obtain ⟨m8, st8, F8, v2, e8, T8, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr6.next)
    (v := .int (d : Int)) F7 s2g (by omega) rfl (rvalue_use v5.operand) (bits_holds64 hd)
  -- `live 6`; `d - low_bits` into it.
  let fr8 := fr6.next.next
  obtain ⟨m9, st9, F9, s6, e9, T9, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr8) (x := 6)
    (b0 := N + 6) F8 rfl rfl rfl
  let fr9 : Frame := { fr8 with locals := fr8.locals.set 6 m8.next }.next
  have v2a := T9 2 _ _ _ (by decide) (by omega) (by omega) v2
  let s := (d + 2 ^ 64 - lowBits) % 2 ^ 64
  have hs : s < 2 ^ 64 := Nat.mod_lt _ (by decide)
  obtain ⟨m10, st10, F10, v6, e10, T10, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr9)
    (v := .int (s : Int)) F9 s6 (by omega) rfl (rvalue_binop' v2a.int (int_const _) (bits_sub64 hd hL))
    (bits_holds64 hs)
  have v2b := T10 2 _ _ _ (by omega) v2a
  -- `live 7`; `~d` into it.
  let fr10 := fr9.next
  obtain ⟨m11, st11, F11, s7, e11, T11, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr10) (x := 7)
    (b0 := N + 7) F10 rfl rfl rfl
  let fr11 : Frame := { fr10 with locals := fr10.locals.set 7 m10.next }.next
  have v2c := T11 2 _ _ _ (by decide) (by omega) (by omega) v2b
  have v6c := T11 6 _ _ _ (by decide) (by omega) (by omega) v6
  have hn : ones ^^^ d < 2 ^ 64 := Nat.xor_lt_two_pow (by decide) hd
  obtain ⟨m12, st12, F12, v7, e12, T12, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr11)
    (v := .int ((ones ^^^ d : Nat) : Int)) F11 s7 (by omega) rfl
    (by rw [rvalue_bitop' v2c.int (int_const _), bits_xor_ones hd]) (bits_holds64 hn)
  have v6d := T12 6 _ _ _ (by omega) v6c
  -- `live 8`; `(d - low_bits) & ~d` into it.
  let fr12 := fr11.next
  obtain ⟨m13, st13, F13, s8, e13, T13, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr12) (x := 8)
    (b0 := N + 8) F12 rfl rfl rfl
  let fr13 : Frame := { fr12 with locals := fr12.locals.set 8 m12.next }.next
  have v6e := T13 6 _ _ _ (by decide) (by omega) (by omega) v6d
  have v7e := T13 7 _ _ _ (by decide) (by omega) (by omega) v7
  have ha : s &&& (ones ^^^ d) < 2 ^ 64 := Nat.and_lt_two_pow _ hn
  obtain ⟨m14, st14, F14, v8, e14, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr13)
    (v := .int ((s &&& (ones ^^^ d) : Nat) : Int)) F13 s8 (by omega) rfl
    (by rw [rvalue_bitop' v6e.int v7e.int, bits_bitop64 .and hs hn]) (bits_holds64 ha)
  -- `live 9`; `& high_bits` into it; returned.
  let fr14 := fr13.next
  obtain ⟨m15, st15, F15, s9, e15, T15, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr14) (x := 9)
    (b0 := N + 9) F14 rfl rfl rfl
  let fr15 : Frame := { fr14 with locals := fr14.locals.set 9 m14.next }.next
  have v8f := T15 8 _ _ _ (by decide) (by omega) (by omega) v8
  have hr : matchW w t < 2 ^ 64 := Nat.and_lt_two_pow _ (by decide)
  obtain ⟨m16, st16, F16, v9, e16, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr15)
    (v := .int (matchW w t : Int)) F15 s9 (by omega) rfl
    (by rw [rvalue_bitop' v8f.int (int_const _)]
        exact congrArg (fun n => Res.ok (m15, Value.int n)) (bits_bitop64 .and (b := highBits) ha (by decide)))
    (bits_holds64 hr)
  obtain ⟨st17, U⟩ := bits_ret_step (P := program) (o := orc) (k := k) (fr := fr15.next) F16 v9 rfl
  have R : BitsReach program orc (matchFn.call m [.int w, .int t] k) _ :=
    (BitsReach.one (by rw [enter_call k acc]; exact st1)).trans (BitsReach.one st2) |>.trans (BitsReach.one st3)
      |>.trans (BitsReach.one st4) |>.trans (BitsReach.one st5) |>.trans (BitsReach.one st6)
      |>.trans (BitsReach.one st7) |>.trans (BitsReach.one st8) |>.trans (BitsReach.one st9)
      |>.trans (BitsReach.one st10) |>.trans (BitsReach.one st11) |>.trans (BitsReach.one st12)
      |>.trans (BitsReach.one st13) |>.trans (BitsReach.one st14) |>.trans (BitsReach.one st15)
      |>.trans (BitsReach.one st16) |>.trans (BitsReach.one st17)
  exact R.done (r := .ret (some (.int (matchW w t)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩


theorem bits_rvalue_shift {m m1 m2 : Mem} {fr : Frame} {op : ShiftOp} {ty : IntTy} {a b : Operand} {x n r : Int}
    (ha : m.int fr a = .ok (m1, x)) (hb : m1.int fr b = .ok (m2, n)) (hc : op.eval ty x n = .ok r) :
    m.rvalue fr (.shift op ty a b) = .ok (m2, .int r) := by
  simp only [Mem.rvalue, ha, hb, hc, Res.ok_bind, Res.pure_eq]

theorem bits_rvalue_count {m m1 m2 : Mem} {fr : Frame} {op : CountOp} {ty : IntTy} {a b : Operand} {x y : Int}
    (ha : m.int fr a = .ok (m1, x)) (hb : m1.int fr b = .ok (m2, y)) :
    m.rvalue fr (.count op ty a b) = .ok (m2, .int (op.eval ty x y)) := by
  simp only [Mem.rvalue, ha, hb, Res.ok_bind, Res.pure_eq]

/-! ## `Group::matchEmpty` and `Group::matchEmptyOrRemoved` -/

set_option maxHeartbeats 1600000 in
theorem matchEmpty_correct (w : Nat) :
    Triple program matchEmptyFn (WordPre w) (RetPost (.int (matchEmptyW w))) := by
  intro orc m vs k ⟨fresh, hvs, hw⟩
  subst hvs
  have acc : matchEmptyFn.accepts [.int w] = true := by
    simp [Func.accepts, matchEmptyFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals matchEmptyFn.locals [.int w]).1
  let fr := entry matchEmptyFn m
  have nE : mE.next = N + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int w) := enter_param rfl rfl
  have F0 : BitsFr m mE fr.locals := BitsFr.enter fresh
  -- `live 1`; 1 into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, st2, F2, v1, e2, T2, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr1)
    (v := .int ((1 : Nat) : Int)) F1 s1 (by omega) rfl (rvalue_cast_eq (int_const 1) rfl) (bits_holds64 (by decide))
  have v0b := T2 0 _ _ _ (by omega) v0a
  -- `live 2`; `7 - 1` into it.
  let fr2 := fr1.next
  obtain ⟨m3, st3, F3, s2, e3, T3, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr2) (x := 2)
    (b0 := N + 2) F2 rfl rfl rfl
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have v0c := T3 0 _ _ _ (by decide) (by omega) (by omega) v0b
  have v1c := T3 1 _ _ _ (by decide) (by omega) (by omega) v1
  obtain ⟨m4, st4, F4, v2, e4, T4, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr3)
    (v := .int ((6 : Nat) : Int)) F3 s2 (by omega) rfl
    (rvalue_binop' (int_const _) v1c.int (bits_sub64 (a := 7) (b := 1) (by decide) (by decide))) (bits_holds64 (by decide))
  have v0d := T4 0 _ _ _ (by omega) v0c
  -- `live 3`; `word << 6` into it.
  let fr4 := fr3.next
  obtain ⟨m5, st5, F5, s3, e5, T5, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr4) (x := 3)
    (b0 := N + 3) F4 rfl rfl rfl
  let fr5 : Frame := { fr4 with locals := fr4.locals.set 3 m4.next }.next
  have v0e := T5 0 _ _ _ (by decide) (by omega) (by omega) v0d
  have v2e := T5 2 _ _ _ (by decide) (by omega) (by omega) v2
  have h3 : w * 2 ^ 6 % 2 ^ 64 < 2 ^ 64 := Nat.mod_lt _ (by decide)
  obtain ⟨m6, st6, F6, v3, e6, T6, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr5)
    (v := .int ((w * 2 ^ 6 % 2 ^ 64 : Nat) : Int)) F5 s3 (by omega) rfl
    (bits_rvalue_shift v0e.int v2e.int (bits_shl64 hw (by decide))) (bits_holds64 h3)
  have v0f := T6 0 _ _ _ (by omega) v0e
  -- `live 4`; `~(word << 6)` into it.
  let fr6 := fr5.next
  obtain ⟨m7, st7, F7, s4, e7, T7, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr6) (x := 4)
    (b0 := N + 4) F6 rfl rfl rfl
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 4 m6.next }.next
  have v0g := T7 0 _ _ _ (by decide) (by omega) (by omega) v0f
  have v3g := T7 3 _ _ _ (by decide) (by omega) (by omega) v3
  have h4 : ones ^^^ (w * 2 ^ 6 % 2 ^ 64) < 2 ^ 64 := Nat.xor_lt_two_pow (by decide) h3
  obtain ⟨m8, st8, F8, v4, e8, T8, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr7)
    (v := .int ((ones ^^^ (w * 2 ^ 6 % 2 ^ 64) : Nat) : Int)) F7 s4 (by omega) rfl
    (by rw [rvalue_bitop' v3g.int (int_const _), bits_xor_ones h3]) (bits_holds64 h4)
  have v0h := T8 0 _ _ _ (by omega) v0g
  -- `live 5`; `word & ~(word << 6)` into it.
  let fr8 := fr7.next
  obtain ⟨m9, st9, F9, s5, e9, T9, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr8) (x := 5)
    (b0 := N + 5) F8 rfl rfl rfl
  let fr9 : Frame := { fr8 with locals := fr8.locals.set 5 m8.next }.next
  have v0i := T9 0 _ _ _ (by decide) (by omega) (by omega) v0h
  have v4i := T9 4 _ _ _ (by decide) (by omega) (by omega) v4
  have h5 : w &&& (ones ^^^ (w * 2 ^ 6 % 2 ^ 64)) < 2 ^ 64 := Nat.and_lt_two_pow _ h4
  obtain ⟨m10, st10, F10, v5, e10, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr9)
    (v := .int ((w &&& (ones ^^^ (w * 2 ^ 6 % 2 ^ 64)) : Nat) : Int)) F9 s5 (by omega) rfl
    (by rw [rvalue_bitop' v0i.int v4i.int, bits_bitop64 .and hw h4]) (bits_holds64 h5)
  -- `live 6`; `& high_bits` into it; returned.
  let fr10 := fr9.next
  obtain ⟨m11, st11, F11, s6, e11, T11, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr10) (x := 6)
    (b0 := N + 6) F10 rfl rfl rfl
  let fr11 : Frame := { fr10 with locals := fr10.locals.set 6 m10.next }.next
  have v5j := T11 5 _ _ _ (by decide) (by omega) (by omega) v5
  have hr : matchEmptyW w < 2 ^ 64 := Nat.and_lt_two_pow _ (by decide)
  obtain ⟨m12, st12, F12, v6, e12, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr11)
    (v := .int (matchEmptyW w : Int)) F11 s6 (by omega) rfl
    (by rw [rvalue_bitop' v5j.int (int_const _)]
        exact congrArg (fun n => Res.ok (m11, Value.int n)) (bits_bitop64 .and (b := highBits) h5 (by decide)))
    (bits_holds64 hr)
  obtain ⟨st13, U⟩ := bits_ret_step (P := program) (o := orc) (k := k) (fr := fr11.next) F12 v6 rfl
  have R : BitsReach program orc (matchEmptyFn.call m [.int w] k) _ :=
    (BitsReach.one (by rw [enter_call k acc]; exact st1)).trans (BitsReach.one st2) |>.trans (BitsReach.one st3)
      |>.trans (BitsReach.one st4) |>.trans (BitsReach.one st5) |>.trans (BitsReach.one st6)
      |>.trans (BitsReach.one st7) |>.trans (BitsReach.one st8) |>.trans (BitsReach.one st9)
      |>.trans (BitsReach.one st10) |>.trans (BitsReach.one st11) |>.trans (BitsReach.one st12)
      |>.trans (BitsReach.one st13)
  exact R.done (r := .ret (some (.int (matchEmptyW w)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

set_option maxHeartbeats 1600000 in
theorem matchFree_correct (w : Nat) :
    Triple program matchEmptyOrRemovedFn (WordPre w) (RetPost (.int (matchFreeW w))) := by
  intro orc m vs k ⟨fresh, hvs, hw⟩
  subst hvs
  have acc : matchEmptyOrRemovedFn.accepts [.int w] = true := by
    simp [Func.accepts, matchEmptyOrRemovedFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals matchEmptyOrRemovedFn.locals [.int w]).1
  let fr := entry matchEmptyOrRemovedFn m
  have nE : mE.next = N + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int w) := enter_param rfl rfl
  have F0 : BitsFr m mE fr.locals := BitsFr.enter fresh
  -- `live 1`; `word << 7` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have h1 : w * 2 ^ 7 % 2 ^ 64 < 2 ^ 64 := Nat.mod_lt _ (by decide)
  obtain ⟨m2, st2, F2, v1, e2, T2, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr1)
    (v := .int ((w * 2 ^ 7 % 2 ^ 64 : Nat) : Int)) F1 s1 (by omega) rfl
    (bits_rvalue_shift v0a.int (int_const 7) (bits_shl64 (n := 7) hw (by decide))) (bits_holds64 h1)
  have v0b := T2 0 _ _ _ (by omega) v0a
  -- `live 2`; `~(word << 7)` into it.
  let fr2 := fr1.next
  obtain ⟨m3, st3, F3, s2, e3, T3, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr2) (x := 2)
    (b0 := N + 2) F2 rfl rfl rfl
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have v0c := T3 0 _ _ _ (by decide) (by omega) (by omega) v0b
  have v1c := T3 1 _ _ _ (by decide) (by omega) (by omega) v1
  have h2 : ones ^^^ (w * 2 ^ 7 % 2 ^ 64) < 2 ^ 64 := Nat.xor_lt_two_pow (by decide) h1
  obtain ⟨m4, st4, F4, v2, e4, T4, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr3)
    (v := .int ((ones ^^^ (w * 2 ^ 7 % 2 ^ 64) : Nat) : Int)) F3 s2 (by omega) rfl
    (by rw [rvalue_bitop' v1c.int (int_const _), bits_xor_ones h1]) (bits_holds64 h2)
  have v0d := T4 0 _ _ _ (by omega) v0c
  -- `live 3`; `word & ~(word << 7)` into it.
  let fr4 := fr3.next
  obtain ⟨m5, st5, F5, s3, e5, T5, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr4) (x := 3)
    (b0 := N + 3) F4 rfl rfl rfl
  let fr5 : Frame := { fr4 with locals := fr4.locals.set 3 m4.next }.next
  have v0e := T5 0 _ _ _ (by decide) (by omega) (by omega) v0d
  have v2e := T5 2 _ _ _ (by decide) (by omega) (by omega) v2
  have h3 : w &&& (ones ^^^ (w * 2 ^ 7 % 2 ^ 64)) < 2 ^ 64 := Nat.and_lt_two_pow _ h2
  obtain ⟨m6, st6, F6, v3, e6, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr5)
    (v := .int ((w &&& (ones ^^^ (w * 2 ^ 7 % 2 ^ 64)) : Nat) : Int)) F5 s3 (by omega) rfl
    (by rw [rvalue_bitop' v0e.int v2e.int, bits_bitop64 .and hw h2]) (bits_holds64 h3)
  -- `live 4`; `& high_bits` into it; returned.
  let fr6 := fr5.next
  obtain ⟨m7, st7, F7, s4, e7, T7, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr6) (x := 4)
    (b0 := N + 4) F6 rfl rfl rfl
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 4 m6.next }.next
  have v3g := T7 3 _ _ _ (by decide) (by omega) (by omega) v3
  have hr : matchFreeW w < 2 ^ 64 := Nat.and_lt_two_pow _ (by decide)
  obtain ⟨m8, st8, F8, v4, e8, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr7)
    (v := .int (matchFreeW w : Int)) F7 s4 (by omega) rfl
    (by rw [rvalue_bitop' v3g.int (int_const _)]
        exact congrArg (fun n => Res.ok (m7, Value.int n)) (bits_bitop64 .and (b := highBits) h3 (by decide)))
    (bits_holds64 hr)
  obtain ⟨st9, U⟩ := bits_ret_step (P := program) (o := orc) (k := k) (fr := fr7.next) F8 v4 rfl
  have R : BitsReach program orc (matchEmptyOrRemovedFn.call m [.int w] k) _ :=
    (BitsReach.one (by rw [enter_call k acc]; exact st1)).trans (BitsReach.one st2) |>.trans (BitsReach.one st3)
      |>.trans (BitsReach.one st4) |>.trans (BitsReach.one st5) |>.trans (BitsReach.one st6)
      |>.trans (BitsReach.one st7) |>.trans (BitsReach.one st8) |>.trans (BitsReach.one st9)
  exact R.done (r := .ret (some (.int (matchFreeW w)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩


/-! ## `countr_zero`, `countl_zero`, `Group::first` and `Group::lastFromEnd` -/

theorem bits_trailingZeros_le : ∀ (w x : Nat), trailingZeros w x ≤ w
  | 0, _ => Nat.le_refl _
  | w + 1, x => by
    unfold trailingZeros
    split
    · omega
    · have := bits_trailingZeros_le w (x / 2); omega

/-- `countr_zero` of a word: its trailing zeros, 64 for 0. -/
def ctzW (x : Nat) : Nat := if x = 0 then 64 else trailingZeros 64 x

/-- `countl_zero` of a word: its leading zeros, 64 for 0. -/
def clzW (x : Nat) : Nat := if x = 0 then 64 else 64 - (Nat.log2 x + 1)

theorem ctzW_le (x : Nat) : ctzW x ≤ 64 := by
  unfold ctzW; split
  · omega
  · exact bits_trailingZeros_le 64 x

theorem clzW_le (x : Nat) : clzW x ≤ 64 := by unfold clzW; split <;> omega

theorem bits_ctz_eval {x : Nat} (hx : x < 2 ^ 64) : CountOp.eval .ctz ⟨64, false⟩ x 64 = ((ctzW x : Nat) : Int) := by
  simp only [CountOp.eval, bits_bitsOf64 hx, ctzW]
  by_cases h : x = 0 <;> simp [h]

theorem bits_clz_eval {x : Nat} (hx : x < 2 ^ 64) : CountOp.eval .clz ⟨64, false⟩ x 64 = ((clzW x : Nat) : Int) := by
  simp only [CountOp.eval, bits_bitsOf64 hx, clzW]
  by_cases h : x = 0
  · simp [h]
  · have := (Nat.log2_lt h).2 hx
    simp [h]; omega

theorem bits_holds32 {a : Nat} (ha : a ≤ 64) : (i32 : MemTy).admits (.int a) = true := by
  simp [MemTy.admits, TbcCore.IntTy.holds]; omega

/-- `__builtin_ctzg` or `__builtin_clzg` with 64 for 0, into an `int`, returned. -/
private theorem count_core (f : Func) (op : CountOp) (val : Nat → Nat) (hle : ∀ x, val x ≤ 64)
    (hev : ∀ x : Nat, x < 2 ^ 64 → CountOp.eval op ⟨64, false⟩ x 64 = ((val x : Nat) : Int))
    (hl : f.locals = [.val u64, .val i32]) (hp : f.params = 1)
    (hb : f.blocks =
      [{ stmts := [.live 1, .assign (.var 1) (.count op ⟨64, false⟩ (.copy (.var 0)) (.const 64))],
         term := .ret (some (.copy (.var 1))), unwind := none }]) (x : Nat) :
    Triple program f (WordPre x) (RetPost (.int (val x))) := by
  intro orc m vs k ⟨fresh, hvs, hx⟩
  subst hvs
  have acc : f.accepts [.int x] = true := by
    simp [Func.accepts, hl, hp, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals f.locals [.int x]).1
  let fr := entry f m
  have nE : mE.next = N + 2 := by rw [enter_next, hl]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int x) := enter_param (by rw [hl]; rfl) rfl
  have F0 : BitsFr m mE fr.locals := BitsFr.enter fresh
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) (ty := i32) F0 (by simp [fr, hb]) (by simp [fr, hl, N]) (by simp [fr, hl])
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, st2, F2, v1, e2, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k) (fr := fr1)
    (rv := .count op ⟨64, false⟩ (.copy (.var 0)) (.const 64)) (v := .int ((val x : Nat) : Int)) F1 s1 (by omega)
    (by simp [fr1, fr, hb]) (by rw [bits_rvalue_count v0a.int (int_const 64), hev x hx]) (bits_holds32 (hle x))
  obtain ⟨st3, U⟩ := bits_ret_step (P := program) (o := orc) (k := k) (fr := fr1.next) F2 v1 (by simp [fr1, fr, hb])
  have R : BitsReach program orc (f.call m [.int x] k) _ :=
    (BitsReach.one (by rw [enter_call k acc]; exact st1)).trans (BitsReach.one st2) |>.trans (BitsReach.one st3)
  exact R.done (r := .ret (some (.int (val x)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

theorem countrZeroBuiltin_correct (x : Nat) :
    Triple program __countr_zeroFn (WordPre x) (RetPost (.int (ctzW x))) :=
  count_core _ .ctz ctzW ctzW_le (fun _ h => bits_ctz_eval h) rfl rfl rfl x

theorem countlZeroBuiltin_correct (x : Nat) :
    Triple program __countl_zeroFn (WordPre x) (RetPost (.int (clzW x))) :=
  count_core _ .clz clzW clzW_le (fun _ h => bits_clz_eval h) rfl rfl rfl x

theorem bits_finds :
    program.find __countr_zeroFn.name = some __countr_zeroFn ∧ program.find __countl_zeroFn.name = some __countl_zeroFn ∧
      program.find countr_zeroFn.name = some countr_zeroFn ∧ program.find countl_zeroFn.name = some countl_zeroFn := by
  decide +kernel

/-- `std::countr_zero` or `std::countl_zero`: the builtin's value, into an `int`, returned. -/
private theorem countWrap_core (f g : Func) (val : Nat → Nat) (hle : ∀ x, val x ≤ 64)
    (spec : ∀ x, Triple program g (WordPre x) (RetPost (.int (val x)))) (found : program.find g.name = some g)
    (hl : f.locals = [.val u64, .val i32]) (hp : f.params = 1)
    (hb : f.blocks =
      [{ stmts := [.live 1, .call (some (.var 1)) g.name [.copy (.var 0)]],
         term := .ret (some (.copy (.var 1))), unwind := none }]) (x : Nat) :
    Triple program f (WordPre x) (RetPost (.int (val x))) := by
  intro orc m vs k ⟨fresh, hvs, hx⟩
  subst hvs
  have acc : f.accepts [.int x] = true := by
    simp [Func.accepts, hl, hp, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals f.locals [.int x]).1
  let fr := entry f m
  have nE : mE.next = N + 2 := by rw [enter_next, hl]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int x) := enter_param (by rw [hl]; rfl) rfl
  have F0 : BitsFr m mE fr.locals := BitsFr.enter fresh
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) (ty := i32) F0 (by simp [fr, hb]) (by simp [fr, hl, N]) (by simp [fr, hl])
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, k2, u2, R2⟩ := bits_call_ret (o := orc) (k := k) (fr := fr1) (dest := some (.var 1)) (spec x) (by simp [fr1, fr, hb])
    (bits_operands_cons v0a.operand bits_operands_nil) found ⟨F1.inv.fresh, rfl, hx⟩
  obtain ⟨m3, st3, F3, v1, -, -, -⟩ := bits_resume_step (P := program) (o := orc) (k := k2) (fr := fr1)
    (g := g.name) (args := [.copy (.var 0)]) (v := .int ((val x : Nat) : Int)) F1 u2 s1 (by omega) (by omega)
    (by simp [fr1, fr, hb]) (bits_holds32 (hle x))
  obtain ⟨st4, U⟩ := bits_ret_step (P := program) (o := orc) (k := k2) (fr := fr1.next) F3 v1 (by simp [fr1, fr, hb])
  have R : BitsReach program orc (f.call m [.int x] k) _ :=
    (BitsReach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (BitsReach.one st3)
      |>.trans (BitsReach.one st4)
  exact R.done (r := .ret (some (.int (val x)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

theorem countrZero_correct (x : Nat) : Triple program countr_zeroFn (WordPre x) (RetPost (.int (ctzW x))) :=
  countWrap_core _ _ ctzW ctzW_le countrZeroBuiltin_correct bits_finds.1 rfl rfl rfl x

theorem countlZero_correct (x : Nat) : Triple program countl_zeroFn (WordPre x) (RetPost (.int (clzW x))) :=
  countWrap_core _ _ clzW clzW_le countlZeroBuiltin_correct bits_finds.2.1 rfl rfl rfl x

/-- `count(word) >> 3`, of `Group::first` and `Group::lastFromEnd`. -/
private theorem group_core (f g : Func) (val : Nat → Nat) (hle : ∀ x, val x ≤ 64)
    (spec : ∀ x, Triple program g (WordPre x) (RetPost (.int (val x)))) (found : program.find g.name = some g)
    (hl : f.locals = [.val u64, .val i32, .val u64, .val u64]) (hp : f.params = 1)
    (hb : f.blocks =
      [{ stmts := [.live 1, .call (some (.var 1)) g.name [.copy (.var 0)], .live 2,
           .assign (.var 2) (.cast ⟨64, false⟩ (.copy (.var 1))), .live 3,
           .assign (.var 3) (.shift .shr ⟨64, false⟩ (.copy (.var 2)) (.const 3))],
         term := .ret (some (.copy (.var 3))), unwind := none }]) (x : Nat) :
    Triple program f (WordPre x) (RetPost (.int (val x / 8))) := by
  intro orc m vs k ⟨fresh, hvs, hx⟩
  subst hvs
  have acc : f.accepts [.int x] = true := by
    simp [Func.accepts, hl, hp, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals f.locals [.int x]).1
  let fr := entry f m
  have nE : mE.next = N + 4 := by rw [enter_next, hl]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int x) := enter_param (by rw [hl]; rfl) rfl
  have F0 : BitsFr m mE fr.locals := BitsFr.enter fresh
  have hv := hle x
  -- `live 1`; the count into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := bits_live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) (ty := i32) F0 (by simp [fr, hb]) (by simp [fr, hl, N]) (by simp [fr, hl])
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, k2, u2, R2⟩ := bits_call_ret (o := orc) (k := k) (fr := fr1) (dest := some (.var 1)) (spec x) (by simp [fr1, fr, hb])
    (bits_operands_cons v0a.operand bits_operands_nil) found ⟨F1.inv.fresh, rfl, hx⟩
  obtain ⟨m3, st3, F3, v1, e3, -, -⟩ := bits_resume_step (P := program) (o := orc) (k := k2) (fr := fr1)
    (g := g.name) (args := [.copy (.var 0)]) (v := .int ((val x : Nat) : Int)) F1 u2 s1 (by omega) (by omega)
    (by simp [fr1, fr, hb]) (bits_holds32 hv)
  -- `live 2`; as `uint64_t` into it.
  let fr3 := fr1.next
  obtain ⟨m4, st4, F4, s2, e4, T4, -⟩ := bits_live_step (P := program) (o := orc) (k := k2) (fr := fr3) (x := 2)
    (b0 := N + 2) (ty := u64) F3 (by simp [fr3, fr1, fr, hb]) (by simp [fr3, fr1, fr, hl, N])
    (by simp [fr3, fr1, fr, hl])
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 2 m3.next }.next
  have v1d := T4 1 _ _ _ (by decide) (by omega) (by omega) v1
  obtain ⟨m5, st5, F5, v2, e5, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k2) (fr := fr4)
    (rv := .cast ⟨64, false⟩ (.copy (.var 1))) (v := .int ((val x : Nat) : Int)) F4 s2 (by omega) (by simp [fr4, fr3, fr1, fr, hb])
    (rvalue_cast_eq v1d.int (bits_wrap64 (by omega))) (bits_holds64 (by omega))
  -- `live 3`; `>> 3` into it; returned.
  let fr5 := fr4.next
  obtain ⟨m6, st6, F6, s3, e6, T6, -⟩ := bits_live_step (P := program) (o := orc) (k := k2) (fr := fr5) (x := 3)
    (b0 := N + 3) (ty := u64) F5 (by simp [fr5, fr4, fr3, fr1, fr, hb]) (by simp [fr5, fr4, fr3, fr1, fr, hl, N])
    (by simp [fr5, fr4, fr3, fr1, fr, hl])
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m5.next }.next
  have v2f := T6 2 _ _ _ (by decide) (by omega) (by omega) v2
  obtain ⟨m7, st7, F7, v3, e7, -, -⟩ := bits_assign_step (P := program) (o := orc) (k := k2) (fr := fr6)
    (rv := .shift .shr ⟨64, false⟩ (.copy (.var 2)) (.const 3)) (v := .int ((val x / 2 ^ 3 : Nat) : Int)) F6 s3 (by omega) (by simp [fr6, fr5, fr4, fr3, fr1, fr, hb])
    (bits_rvalue_shift v2f.int (int_const 3) (bits_shr64 (n := 3) (by omega) (by decide))) (bits_holds64 (by omega))
  obtain ⟨st8, U⟩ := bits_ret_step (P := program) (o := orc) (k := k2) (fr := fr6.next) F7 v3
    (by simp [fr6, fr5, fr4, fr3, fr1, fr, hb])
  have R : BitsReach program orc (f.call m [.int x] k) _ :=
    (BitsReach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (BitsReach.one st3)
      |>.trans (BitsReach.one st4) |>.trans (BitsReach.one st5) |>.trans (BitsReach.one st6)
      |>.trans (BitsReach.one st7) |>.trans (BitsReach.one st8)
  exact R.done (r := .ret (some (.int (val x / 8)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

theorem first_correct (x : Nat) : Triple program firstFn (WordPre x) (RetPost (.int (firstW x))) :=
  group_core _ _ ctzW ctzW_le countrZero_correct bits_finds.2.2.1 rfl rfl rfl x

theorem lastFromEnd_correct (x : Nat) :
    Triple program lastFromEndFn (WordPre x) (RetPost (.int (lastFromEndW x))) :=
  group_core _ _ clzW clzW_le countlZero_correct bits_finds.2.2.2 rfl rfl rfl x


/-! ## No step changes the globals

`GlobalAt` names a global's block through `Mem.globals`, which the program's load fixes: every step,
and so every run, keeps it, also across a call whose triple does not say so. -/

section Globals

variable {P : Program} {o : Oracle} {fr : Frame}

theorem bits_globals_load {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.load p ty = .ok (m', v)) :
    m'.globals = m.globals := by
  unfold Mem.load at h
  obtain ⟨⟨b, off, t⟩, -, h⟩ := bind_ok h
  obtain ⟨a, -, h⟩ := bind_ok h
  obtain ⟨w, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  rfl

theorem bits_globals_store {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') :
    m'.globals = m.globals := by
  unfold Mem.store at h
  split at h
  · obtain ⟨⟨b, off, t⟩, -, h⟩ := bind_ok h
    obtain ⟨a, -, h⟩ := bind_ok h
    cases pure_ok h
    rfl
  · cases h

theorem bits_globals_kill {m m' : Mem} {p : Value} {ty : MemTy} (h : m.kill p ty = .ok m') : m'.globals = m.globals := by
  unfold Mem.kill at h
  obtain ⟨⟨b, off, t⟩, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨a, -, h⟩ := bind_ok h
  cases pure_ok h
  rfl

theorem bits_globals_extern {k : Nat} {m : Mem} {e : Extern} {vs : List Value} {m' : Mem} {k' : Nat}
    {v : Option Value} (h : e.run o k m vs = .ok (m', k', v)) : m'.globals = m.globals := by
  unfold Extern.run at h
  split at h
  · split at h
    · split at h
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  · split at h
    · split at h
      · split at h
        · obtain ⟨m1, h1, h⟩ := bind_ok h
          cases (Prod.mk.inj (pure_ok h)).1
          rw [bits_globals_store h1]; rfl
        · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
  · split at h
    · obtain ⟨a, -, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨⟨bs, os, ts⟩, -, h⟩ := bind_ok h
      split at h
      · cases h
      · obtain ⟨a, -, h⟩ := bind_ok h
        obtain ⟨a', -, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨⟨bs, os, ts⟩, -, h⟩ := bind_ok h
      obtain ⟨a, -, h⟩ := bind_ok h
      obtain ⟨a', -, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨a, -, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · cases h

theorem bits_globals_place {m m' : Mem} {p : Place} {ptr : Value} {ty : MemTy}
    (h : m.place fr p = .ok (m', ptr, ty)) : m'.globals = m.globals := by
  cases p with
  | var x =>
    unfold Mem.place at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl
  | «at» r off ty =>
    unfold Mem.place at h
    obtain ⟨_, -, h⟩ := bind_ok h
    obtain ⟨⟨m1, base⟩, h1, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact bits_globals_load h1

theorem bits_globals_operand {m m' : Mem} {op : Operand} {v : Value} (h : m.operand fr op = .ok (m', v)) :
    m'.globals = m.globals := by
  cases op with
  | const n => cases (Prod.mk.inj (pure_ok h)).1; rfl
  | copy p =>
    unfold Mem.operand at h
    obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
    exact (bits_globals_load h).trans (bits_globals_place h1)
  | null => cases (Prod.mk.inj (pure_ok h)).1; rfl
  | addr x =>
    unfold Mem.operand at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl
  | global g =>
    unfold Mem.operand at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl

theorem bits_globals_int {m m' : Mem} {op : Operand} {n : Int} (h : m.int fr op = .ok (m', n)) :
    m'.globals = m.globals := by
  unfold Mem.int at h
  obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
  cases v with
  | int _ => cases (Prod.mk.inj (pure_ok h)).1; exact bits_globals_operand h1
  | _ => cases h

theorem bits_globals_operands {m m' : Mem} {ops : List Operand} {vs : List Value}
    (h : m.operands fr ops = .ok (m', vs)) : m'.globals = m.globals := by
  induction ops generalizing m vs with
  | nil => cases (Prod.mk.inj (pure_ok h)).1; rfl
  | cons op ops ih =>
    unfold Mem.operands at h
    obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, vs'⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (ih h2).trans (bits_globals_operand h1)

theorem bits_globals_rvalue {m m' : Mem} {rv : Rvalue} {v : Value} (h : m.rvalue fr rv = .ok (m', v)) :
    m'.globals = m.globals := by
  cases rv with
  | use op => exact bits_globals_operand h
  | binop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (bits_globals_int h2).trans (bits_globals_int h1)
  | cast ty a =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact bits_globals_int h1
  | offset a i scale =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (bits_globals_int h2).trans (bits_globals_operand h1)
  | ptrcmp op a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (bits_globals_operand h2).trans (bits_globals_operand h1)
  | bitop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (bits_globals_int h2).trans (bits_globals_int h1)
  | shift op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (bits_globals_int h2).trans (bits_globals_int h1)
  | count op ty a f =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (bits_globals_int h2).trans (bits_globals_int h1)

theorem bits_globals_write {m m' : Mem} {p : Place} {v : Value} (h : m.write fr p v = .ok m') :
    m'.globals = m.globals := by
  unfold Mem.write at h
  obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
  exact (bits_globals_store h).trans (bits_globals_place h1)

theorem bits_globals_exec {m m' : Mem} {st : Stmt} {fr' : Frame} (h : m.exec fr st = .ok (m', fr')) :
    m'.globals = m.globals := by
  cases st with
  | assign p rv =>
    unfold Mem.exec at h
    obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
    obtain ⟨m2, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (bits_globals_write h2).trans (bits_globals_rvalue h1)
  | kill p =>
    unfold Mem.exec at h
    obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
    obtain ⟨m2, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (bits_globals_kill h2).trans (bits_globals_place h1)
  | live x =>
    simp only [Mem.exec] at h
    split at h
    · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  | dead x =>
    simp only [Mem.exec] at h
    split at h
    · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  | call => cases h

theorem bits_globals_allocLocals {m : Mem} (ts : List LocalTy) (vs : List Value) :
    (m.allocLocals ts vs).1.globals = m.globals := by
  induction ts generalizing m vs with
  | nil => rfl
  | cons t ts ih => exact ih (m := m.alloc _) vs.tail

theorem bits_globals_enter {f : Func} {m m' : Mem} {vs : List Value} {fr' : Frame} (h : f.enter m vs = .ok (m', fr')) :
    m'.globals = m.globals := by
  unfold Func.enter at h
  split at h
  · cases (Prod.mk.inj (Res.ok.inj h)).1
    exact bits_globals_allocLocals _ _
  · cases h

theorem bits_globals_instr {m m' : Mem} {k k' : Nat} {top : List Frame} {st : Status}
    (h : P.instr o m k fr = .ok (m', k', top, st)) : m'.globals = m.globals := by
  unfold Program.instr at h
  split at h
  · cases h
  · split at h
    · obtain ⟨⟨m1, vs⟩, h1, h⟩ := bind_ok h
      dsimp only at h
      split at h
      · obtain ⟨⟨m2, callee⟩, h2, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact (bits_globals_enter h2).trans (bits_globals_operands h1)
      · split at h
        · obtain ⟨⟨m2, k2, v⟩, h2, h⟩ := bind_ok h
          cases (Prod.mk.inj (pure_ok h)).1
          exact (bits_globals_extern h2).trans (bits_globals_operands h1)
        · cases h
    · obtain ⟨⟨m1, fr1⟩, h1, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      exact bits_globals_exec h1
    · split at h
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · obtain ⟨⟨m1, n⟩, h1, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact bits_globals_int h1
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        rw [← bits_globals_operand h1]; rfl
      · cases h
      · cases h
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · split at h
        · cases (Prod.mk.inj (pure_ok h)).1; rfl
        · cases h

theorem bits_globals_resume {m m' : Mem} {v : Option Value} (h : m.resume fr v = .ok m') : m'.globals = m.globals := by
  unfold Mem.resume at h
  split at h
  · split at h
    · exact bits_globals_write h
    · cases h
  · cases h; rfl
  · cases h

theorem bits_globals_step (s : State) : (P.step o s).mem.globals = s.mem.globals := by
  obtain ⟨mem, made, stack, status⟩ := s
  unfold Program.step
  cases status with
  | running =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only
      split
      · rename_i h; exact bits_globals_instr h
      · rfl
      · rfl
  | ret v =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only
      split
      · rename_i h; exact bits_globals_resume h
      · rfl
      · rfl
  | unwind e =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only [State.unwindInto]
      split <;> rfl
  | trap => rfl
  | ub => rfl

/-- A run keeps the globals. -/
theorem bits_run_globals : ∀ (n : Nat) (s : State), (P.run o n s).mem.globals = s.mem.globals
  | 0, _ => rfl
  | n + 1, s => (bits_run_globals n (P.step o s)).trans (bits_globals_step s)

end Globals

/-! ## `readWord` and `Group::load`

`readWord` copies the 8 bytes into its word with `memcpy`, which reads through the root of their block:
`LoadPre` gives that the root may read them, and the bytes the `uint64_t` is made of (`bits_read_word8`). -/

/-- An `int8_t` that reads is a byte of an integer, its value modulo 256. -/
theorem bits_byte_of_read {m : Mem} {b o : Nat} {t : Tag} {z : Int} (h : m.read (.ptr b o t) i8 = some (.int z)) :
    (m.blocks b).alive = true ∧ o + 1 ≤ (m.blocks b).size ∧ (m.blocks b).bytes o = some (.int (z % 256).toNat) := by
  have w : (MemTy.int ⟨8, true⟩).width = 1 := by simp [MemTy.width]
  simp only [Mem.read, w] at h
  split at h
  · rename_i hr
    refine ⟨hr.1, hr.2, ?_⟩
    simp only [Blk.get, w] at h
    cases hb : (m.blocks b).bytes o with
    | none => simp [Blk.intAt, hb] at h
    | some y =>
      cases y with
      | ptr => simp [Blk.intAt, hb] at h
      | int x =>
        by_cases xl : x < 256
        · simp only [Blk.intAt, hb, ite_eq_left xl, Nat.mul_zero, Nat.add_zero, Option.bind_some,
            TbcCore.IntTy.ofBytes_byte true xl, Option.some.injEq, Value.int.injEq] at h
          subst h
          simp only [TbcCore.IntTy.wrap, ite_true, Option.some.injEq, Byte.int.injEq]
          change x = (Int.bmod x 256 % ((256 : Nat) : Int)).toNat
          rw [Int.bmod_emod]; omega
        · simp [Blk.intAt, hb, xl] at h
  · cases h

/-- Eight `int8_t`s that read make the `uint64_t` of their bytes, little endian. -/
theorem bits_read_word8 {m : Mem} {b o : Nat} {t : Tag} {x : Nat → Int}
    (h : ∀ r < 8, m.read (.ptr b (o + r) t) i8 = some (.int (x r))) : m.read (.ptr b o t) u64 = some (.int (word8 x)) := by
  have hb : ∀ r < 8, (m.blocks b).bytes (o + r) = some (.int (x r % 256).toNat) := fun r hr =>
    (bits_byte_of_read (h r hr)).2.2
  obtain ⟨al, sz, -⟩ := bits_byte_of_read (h 7 (by decide))
  have w : (u64 : MemTy).width = 8 := rfl
  have hf : ∀ r < 8, (fun r => (x r % 256).toNat) r < 256 := fun r _ => by simp only; omega
  have hi : (m.blocks b).intAt o 8 = some (word8 x / 256 ^ 0 % 256 ^ 8) := by
    refine Blk.intAt_digits 8 fun i hi => ?_
    rw [hb i hi, Nat.zero_add, show (256 : Nat) ^ i = 2 ^ (8 * i) by rw [Nat.pow_mul], word8_bytes,
      bitsBytes_byte hf hi]
  have e : word8 x / 256 ^ 0 % 256 ^ 8 = word8 x := by
    rw [Nat.pow_zero, Nat.div_one]; exact Nat.mod_eq_of_lt (word8_lt x)
  rw [e] at hi
  have lt := word8_lt x
  have hh : (⟨64, false⟩ : IntTy).holds (word8 x : Int) = true := by
    simp only [TbcCore.IntTy.holds, Bool.false_eq_true, ite_false, Bool.and_eq_true, decide_eq_true_eq]
    exact ⟨Int.natCast_nonneg _, by exact_mod_cast lt⟩
  show (if (m.blocks b).alive = true ∧ o + u64.width ≤ (m.blocks b).size then (m.blocks b).get o u64 else none) = _
  rw [ite_eq_left ⟨al, by rw [w]; omega⟩]
  show ((m.blocks b).intAt o 8).bind ((⟨64, false⟩ : IntTy).ofBytes 8) = _
  rw [hi, Option.bind_some]
  unfold TbcCore.IntTy.ofBytes
  simp only [Bool.false_eq_true, false_and, ite_false]
  rw [ite_eq_left hh]

theorem bits_finds_read :
    program.find "memcpy" = none ∧ program.find firstFn_2.name = some firstFn_2 ∧
      program.find dataFn_3.name = some dataFn_3 ∧ program.find readWordFn.name = some readWordFn := by
  decide +kernel

/-- A call that keeps all but the `n` bytes at `p`, in a block from `N` on, keeps every object below `N`. -/
theorem bits_keepsOut_of_keeps {N M : Nat} {m m' : Mem} {p : Value} {n : Nat} (k : Keeps M m m' p n) (le : N ≤ M)
    (hp : ∀ pb poff pt, p = .ptr pb poff pt → N ≤ pb) : KeepsOut N m m' [] (fun _ => False) :=
  ⟨fun b off t ty lt _ _ => k.read b off t ty (by omega) fun pb poff pt e => Or.inl (by have := hp _ _ _ e; omega),
   fun b off t lt _ _ c => k.can b off t (by omega) (fun pb poff pt e => by have := hp _ _ _ e; omega) c,
   fun b k' lt _ r => k.root b k' (by omega) r, fun b lt _ o => k.own b (by omega) o,
   fun b lt d => k.dead b (by omega) d, fun b lt => k.kind b (by omega)⟩

/-- `dead x` of a local from `m.next` on keeps the frame's invariant. -/
theorem bits_inv_endBlock {rs : List (Value × Nat)} {own : Nat → Prop} {m m1 : Mem} {l : List Nat} {b : Nat}
    (h : Inv rs own m m1 l) (hb : m.next ≤ b) : Inv rs own m (m1.endBlock b) l :=
  ⟨h.fresh.endBlock b, h.conf.of_blocks fun b' al => by
      by_cases e : b' = b
      · subst e; simp [Mem.endBlock] at al
      · exact Mem.endBlock_other _ e,
    h.keeps.trans (KeepsOut.of_eq fun b' lt => Mem.endBlock_other _ (by omega)), h.next, h.above, h.below⟩

/-- A store into a field of an object reached only through its root, through a pointer local. -/
theorem bits_field_store {m : Mem} {fr : Frame} {r rb pb off k : Nat} {ty : MemTy} {v : Value}
    (hr : Val m fr r rb .ptr (.ptr pb off 0)) (own : m.Own pb) (fits : off + k + ty.width ≤ (m.blocks pb).size)
    (adm : ty.admits v = true) :
    ∃ m', m.write fr (.«at» r k ty) v = .ok m' ∧ m.store (.ptr pb (off + k) 0) ty v = .ok m' ∧ m'.Own pb ∧
      m'.read (.ptr pb (off + k) 0) ty = some v ∧ (m'.blocks pb).size = (m.blocks pb).size ∧ m'.next = m.next ∧
      ∀ b', b' ≠ pb → m'.blocks b' = m.blocks b' := by
  have := ty.width_pos
  obtain ⟨m', hs, own', rd, sz, nx, oth⟩ := store_own (off := off + k) own fits adm
  exact ⟨m', write_at hr.loc hr.own hr.read (offset_in k own.1 (by omega)) hs, hs, own', rd, sz, nx, oth⟩

set_option maxHeartbeats 4000000 in
theorem readWord_correct (b o n : Nat) (x : Nat → Int) :
    Triple program readWordFn (LoadPre b o n x) (LoadPost n x) := by
  intro orc m vs k ⟨fresh, hvs, nlt, alb, szb, crb, hx⟩
  subst hvs
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have acc : readWordFn.accepts [.ptr b o 0, .int n] = true := by
    simp [Func.accepts, readWordFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  have nf := bits_finds_read
  let N := m.next
  let mE := (m.allocLocals readWordFn.locals [.ptr b o 0, .int n]).1
  let fr := entry readWordFn m
  have nE : mE.next = N + 9 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr b o 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (N + 1) u64 (.int n) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have low0 : ∀ b', b' < N → mE.blocks b' = m.blocks b' := fun b' lt => enter_low lt
  -- `live 2`, the span by value.
  have h2 : fr.locals[2]? = some (N + 2) := by simp [fr, readWordFn, N]
  have st1 : program.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size), made := k,
        stack := [{ fr with locals := fr.locals.set 2 mE.next }.next], status := .running } :=
    step_stmt (by simp [fr, readWordFn]) (by simp) (exec_live h2 (by simp [fr, readWordFn]))
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  let ob2 := mE.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have own1 : m1.Own ob2 := Mem.own_alloc_fresh _ _ _
  have sz1 : (m1.blocks ob2).size = 16 := size_fresh _ _ _
  have e1 : ∀ b', b' ≠ N + 2 → b' ≠ mE.next → m1.blocks b' = mE.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr b o 0) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (N + 1) u64 (.int n) := v1.live (by decide) (by omega) (by omega)
  -- `live 3`; `&span` into it.
  have h3 : fr1.locals[3]? = some (N + 3) := by simp [fr1, fr, readWordFn, N]
  have st2 := step_live (P := program) (o := orc) (k := k) (more := []) (fr := fr1) (m := m1) (ty := .ptr)
    (by simp [fr1, fr, readWordFn]) h3 (by simp [fr1, fr, readWordFn])
  let m2 := (m1.endBlock (N + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 3 m1.next }.next
  have I2 : Inv [] (fun _ => False) m m2 fr2.locals := I1.live h3 _
  have e2 : ∀ b', b' ≠ N + 3 → b' ≠ m1.next → m2.blocks b' = m1.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have n1 : m1.next = N + 10 := by simp [m1, nE]
  have s32 : Slot m2 fr2 3 m1.next .ptr := live_slot h3 (by simp [fr1, fr, readWordFn])
  have v02 : Val m2 fr2 0 (N + 0) .ptr (.ptr b o 0) := v01.live (by decide) (by omega) (by omega)
  have v12 : Val m2 fr2 1 (N + 1) u64 (.int n) := v11.live (by decide) (by omega) (by omega)
  have own2 : m2.Own ob2 := own1.of_block_eq (e2 _ (by omega) (by omega))
  have sz2 : (m2.blocks ob2).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact sz1
  have locs2 : fr2.locals[2]? = some ob2 := by simp [fr2, fr1, fr, readWordFn, ob2]
  have opa2 : m2.operand fr2 (.addr 2) = .ok (m2, .ptr ob2 0 0) := by
    show (Res.ofOption fr2.locals[2]? >>= fun b => pure (m2, Value.ptr b 0 0)) = _
    rw [locs2]; rfl
  obtain ⟨m3, hw3, v33, o3, n3, f3, a3⟩ := s32.store (v := .ptr ob2 0 0) rfl
  have st3 : program.step orc { mem := m2, made := k, stack := [fr2], status := .running } =
      { mem := m3, made := k, stack := [fr2.next], status := .running } :=
    step_stmt (by simp [fr2, fr1, fr, readWordFn]) (by simp) (exec_assign (rvalue_use opa2) hw3)
  have I3 : Inv [] (fun _ => False) m m3 fr2.locals :=
    I2.local_ (fun b' lt => o3 b' (by omega)) (f3 I2.fresh) a3 (by omega)
  have n3' : m3.next = N + 11 := by rw [n3]; simp [m2, n1]
  have own3 : m3.Own ob2 := own2.of_block_eq (o3 _ (by omega))
  have root3 : m3.Root ob2 16 := by have := own3.root; rwa [o3 _ (by omega), sz2] at this
  -- `span.data_ = data`, `span.size_ = size`.
  let fr3 := fr2.next
  have v03 : Val m3 fr3 0 (N + 0) .ptr (.ptr b o 0) := (v02.of_block_eq (o3 _ (by omega))).next
  have v13 : Val m3 fr3 1 (N + 1) u64 (.int n) := (v12.of_block_eq (o3 _ (by omega))).next
  obtain ⟨m4, hw4, hs4, own4, rd4, sz4, n4, o4⟩ := bits_field_store (k := 0) (ty := .ptr) (v := .ptr b o 0) v33.next own3
    (by rw [o3 _ (by omega), sz2]; decide) rfl
  have st4 : program.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, readWordFn]) (by simp) (exec_assign (rvalue_use v03.operand) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr2.locals :=
    I3.local_ (fun b' lt => o4 b' (by omega)) (I3.fresh.store hs4) (alive_store hs4) (by omega)
  let fr4 := fr3.next
  have v34 : Val m4 fr4 3 m1.next .ptr (.ptr ob2 0 0) := (v33.of_block_eq (o4 _ (by omega))).next.next
  have v14 : Val m4 fr4 1 (N + 1) u64 (.int n) := (v13.of_block_eq (o4 _ (by omega))).next
  obtain ⟨m5, hw5, hs5, own5, rd5, sz5, n5, o5⟩ := bits_field_store (k := 8) (ty := u64) (v := .int n) v34 own4
    (by rw [sz4, o3 _ (by omega), sz2]; decide) (bits_holds64 nlt)
  have st5 : program.step orc { mem := m4, made := k, stack := [fr4], status := .running } =
      { mem := m5, made := k, stack := [fr4.next], status := .running } :=
    step_stmt (by simp [fr4, fr3, fr2, fr1, fr, readWordFn]) (by simp) (exec_assign (rvalue_use v14.operand) hw5)
  have I5 : Inv [] (fun _ => False) m m5 fr2.locals :=
    I4.local_ (fun b' lt => o5 b' (by omega)) (I4.fresh.store hs5) (alive_store hs5) (by omega)
  have rd5' : m5.read (.ptr ob2 0 0) .ptr = some (.ptr b o 0) := by
    rw [read_store_disjoint hs5 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact Or.inl (by decide))]; exact rd4
  have sz5' : (m5.blocks ob2).size = 16 := by rw [sz5, sz4, o3 _ (by omega), sz2]
  have n5' : m5.next = N + 11 := by rw [n5, n4, n3']
  have low5 : ∀ b', b' < N → m5.blocks b' = m.blocks b' := fun b' lt => by
    rw [o5 _ (by omega), o4 _ (by omega), o3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega),
      low0 _ lt]
  -- `live 4`, `live 5`; `0` into both: the word.
  let fr5 := fr4.next
  have h4 : fr5.locals[4]? = some (N + 4) := by simp [fr5, fr4, fr3, fr2, fr1, fr, readWordFn, N]
  have st6 := step_live (P := program) (o := orc) (k := k) (more := []) (fr := fr5) (m := m5) (ty := u64)
    (by simp [fr5, fr4, fr3, fr2, fr1, fr, readWordFn]) h4 (by simp [fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  let m6 := (m5.endBlock (N + 4)).alloc (Blk.fresh .«local» u64.width)
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 4 m5.next }.next
  have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I5.live h4 _
  have e6 : ∀ b', b' ≠ N + 4 → b' ≠ m5.next → m6.blocks b' = m5.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s46 : Slot m6 fr6 4 m5.next u64 := live_slot h4 (by simp [fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  have h5 : fr6.locals[5]? = some (N + 5) := by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, N]
  have st7 := step_live (P := program) (o := orc) (k := k) (more := []) (fr := fr6) (m := m6) (ty := u64)
    (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]) h5 (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  let m7 := (m6.endBlock (N + 5)).alloc (Blk.fresh .«local» u64.width)
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 5 m6.next }.next
  have I7 : Inv [] (fun _ => False) m m7 fr7.locals := I6.live h5 _
  have n6 : m6.next = N + 12 := by simp [m6, n5']
  have e7 : ∀ b', b' ≠ N + 5 → b' ≠ m6.next → m7.blocks b' = m6.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s57 : Slot m7 fr7 5 m6.next u64 := live_slot h5 (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  have s47 : Slot m7 fr7 4 m5.next u64 := s46.live (by decide) (by omega) (by omega)
  obtain ⟨m8, hw8, v58, o8, n8, f8, a8⟩ := s57.store (v := .int ((0 : Nat) : Int)) (bits_holds64 (by decide))
  have st8 : program.step orc { mem := m7, made := k, stack := [fr7], status := .running } =
      { mem := m8, made := k, stack := [fr7.next], status := .running } :=
    step_stmt (by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]) (by simp)
      (exec_assign (rvalue_cast_eq (ty := ⟨64, false⟩) (int_const 0) rfl) hw8)
  have I8 : Inv [] (fun _ => False) m m8 fr7.locals :=
    I7.local_ (fun b' lt => o8 b' (by omega)) (f8 I7.fresh) a8 (by omega)
  let fr8 := fr7.next
  obtain ⟨m9, hw9, v49, o9, n9, f9, a9⟩ := ((s47.of_block_eq (o8 _ (by omega))).next : Slot m8 fr8 4 m5.next u64).store
    (v := .int ((0 : Nat) : Int)) (bits_holds64 (by decide))
  have st9 : program.step orc { mem := m8, made := k, stack := [fr8], status := .running } =
      { mem := m9, made := k, stack := [fr8.next], status := .running } :=
    step_stmt (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]) (by simp)
      (exec_assign (rvalue_use v58.next.operand) hw9)
  have I9 : Inv [] (fun _ => False) m m9 fr7.locals :=
    I8.local_ (fun b' lt => o9 b' (by omega)) (f9 I8.fresh) a9 (by omega)
  have n9' : m9.next = N + 13 := by rw [n9, n8]; simp [m7, n6]
  -- `live 6`, the span `first(8)` gives; `live 7`; `&first` into 7.
  let fr9 := fr8.next
  have h6 : fr9.locals[6]? = some (N + 6) := by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, N]
  have st10 : program.step orc { mem := m9, made := k, stack := [fr9], status := .running } =
      { mem := (m9.endBlock (N + 6)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size), made := k,
        stack := [{ fr9 with locals := fr9.locals.set 6 m9.next }.next], status := .running } :=
    step_stmt (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]) (by simp)
      (exec_live h6 (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]))
  let m10 := (m9.endBlock (N + 6)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size)
  let fr10 : Frame := { fr9 with locals := fr9.locals.set 6 m9.next }.next
  let ob6 := m9.next
  have I10 : Inv [] (fun _ => False) m m10 fr10.locals := I9.live h6 _
  have own10 : m10.Own ob6 := Mem.own_alloc_fresh _ _ _
  have sz10 : (m10.blocks ob6).size = 16 := size_fresh _ _ _
  have e10 : ∀ b', b' ≠ N + 6 → b' ≠ m9.next → m10.blocks b' = m9.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have h7 : fr10.locals[7]? = some (N + 7) := by
    simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, N]
  have st11 := step_live (P := program) (o := orc) (k := k) (more := []) (fr := fr10) (m := m10) (ty := .ptr)
    (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]) h7
    (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  let m11 := (m10.endBlock (N + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr11 : Frame := { fr10 with locals := fr10.locals.set 7 m10.next }.next
  have I11 : Inv [] (fun _ => False) m m11 fr11.locals := I10.live h7 _
  have n10 : m10.next = N + 14 := by simp [m10, n9']
  have e11 : ∀ b', b' ≠ N + 7 → b' ≠ m10.next → m11.blocks b' = m10.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s711 : Slot m11 fr11 7 m10.next .ptr := live_slot h7 (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  have locs11 : fr11.locals[6]? = some ob6 := by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, ob6]
  have opa11 : m11.operand fr11 (.addr 6) = .ok (m11, .ptr ob6 0 0) := by
    show (Res.ofOption fr11.locals[6]? >>= fun b => pure (m11, Value.ptr b 0 0)) = _
    rw [locs11]; rfl
  obtain ⟨m12, hw12, v712, o12, n12, f12, a12⟩ := s711.store (v := .ptr ob6 0 0) rfl
  have st12 : program.step orc { mem := m11, made := k, stack := [fr11], status := .running } =
      { mem := m12, made := k, stack := [fr11.next], status := .running } :=
    step_stmt (by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]) (by simp)
      (exec_assign (rvalue_use opa11) hw12)
  have I12 : Inv [] (fun _ => False) m m12 fr11.locals :=
    I11.local_ (fun b' lt => o12 b' (by omega)) (f12 I11.fresh) a12 (by omega)
  have n12' : m12.next = N + 15 := by rw [n12]; simp [m11, n10]
  -- What the call of `first(8)` sees.
  have b12 : ∀ b', b' < N → m12.blocks b' = m.blocks b' := fun b' lt => by
    rw [o12 _ (by omega), e11 _ (by omega) (by omega), e10 _ (by omega) (by omega), o9 _ (by omega), o8 _ (by omega),
      e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), low5 _ lt]
  have q12 : m12.blocks ob2 = m5.blocks ob2 := by
    rw [o12 _ (by omega), e11 _ (by omega) (by omega), e10 _ (by omega) (by omega), o9 _ (by omega), o8 _ (by omega),
      e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)]
  have r12 : m12.blocks ob6 = m10.blocks ob6 := by rw [o12 _ (by omega), e11 _ (by omega) (by omega)]
  have own12 : m12.Own ob6 := own10.of_block_eq r12
  have own12' : m12.Own ob2 := own5.of_block_eq q12
  let fr12 := fr11.next
  have v3a : Val m5 fr5 3 m1.next .ptr (.ptr ob2 0 0) := (v34.of_block_eq (o5 _ (by omega))).next
  have v3b : Val m6 fr6 3 m1.next .ptr (.ptr ob2 0 0) := v3a.live (by decide) (by omega) (by omega)
  have v3c : Val m7 fr7 3 m1.next .ptr (.ptr ob2 0 0) := v3b.live (by decide) (by omega) (by omega)
  have v3d : Val m9 fr9 3 m1.next .ptr (.ptr ob2 0 0) :=
    ((v3c.of_block_eq (o8 _ (by omega))).next.of_block_eq (o9 _ (by omega))).next
  have v3e : Val m10 fr10 3 m1.next .ptr (.ptr ob2 0 0) := v3d.live (by decide) (by omega) (by omega)
  have v3f : Val m11 fr11 3 m1.next .ptr (.ptr ob2 0 0) := v3e.live (by decide) (by omega) (by omega)
  have v312 : Val m12 fr12 3 m1.next .ptr (.ptr ob2 0 0) := (v3f.of_block_eq (o12 _ (by omega))).next
  have v712 : Val m12 fr12 7 m10.next .ptr (.ptr ob6 0 0) := v712.next
  have s4a : Slot m10 fr10 4 m5.next u64 := v49.next.live (by decide) (by omega) (by omega) |>.toSlot
  have s4b : Slot m11 fr11 4 m5.next u64 := s4a.live (by decide) (by omega) (by omega)
  have s412 : Slot m12 fr12 4 m5.next u64 := (s4b.of_block_eq (o12 _ (by omega))).next
  have ev12 : m12.operands fr12 [.copy (.var 7), .copy (.var 3), .const 8] =
      .ok (m12, [.ptr ob6 0 0, .ptr ob2 0 0, .int 8]) := by
    simp only [Mem.operands, v712.operand, v312.operand, operand_const, Res.ok_bind, Res.pure_eq]
  have pre13 : FirstPre (.ptr ob6 0 0) (.ptr ob2 0 0) b o n 8 m12 [.ptr ob6 0 0, .ptr ob2 0 0, .int 8] :=
    ⟨I12.fresh, rfl, by decide, BoxInt.Mem.Root.canWrite own12.root 0,
      fun _ _ _ e => by cases e; rw [r12, sz10]; decide, own12'.root.canRead 0,
      by rw [read_of_block_eq q12]; exact rd5', by rw [Mem.read_shift, read_of_block_eq q12]; exact rd5, nlt,
      by rw [b12 b blt]; exact alb, by rw [b12 b blt]; exact szb,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  have R12 : BitsReach program orc (readWordFn.call m [.ptr b o 0, .int n] k)
      { mem := m12, made := k, stack := [fr12], status := .running } :=
    (BitsReach.one (by rw [enter_call k acc]; exact st1)).trans (BitsReach.one st2) |>.trans (BitsReach.one st3)
      |>.trans (BitsReach.one st4) |>.trans (BitsReach.one st5) |>.trans (BitsReach.one st6)
      |>.trans (BitsReach.one st7) |>.trans (BitsReach.one st8) |>.trans (BitsReach.one st9)
      |>.trans (BitsReach.one st10) |>.trans (BitsReach.one st11) |>.trans (BitsReach.one st12)
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := orc)
    (s := { mem := m12, made := k, stack := [fr12], status := .running })
    (dest := none) (spanFirst_correct (.ptr ob6 0 0) (.ptr ob2 0 0) b o n 8) rfl rfl
    (by simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, firstFn_2]) ev12
    nf.2.1 pre13
  cases r13 with
  | unwind _ => exact hp13.elim
  | trap =>
    -- Fewer than 8 bytes: libc++'s check traps.
    obtain ⟨lt8, ka⟩ := hp13
    have R : BitsReach program orc (readWordFn.call m [.ptr b o 0, .int n] k) _ := R12.trans ⟨n13, rfl⟩
    exact R.done (r := .trap) ⟨ha13.2.1, ha13.2.2⟩
      ⟨lt8, by rw [ha13.1]; exact I12.keeps.all.trans (ka.mono I12.next)⟩
  | ret rv =>
  cases rv with
  | some _ => exact hp13.elim
  | none =>
  obtain ⟨le8, rd13, rd13', wr13⟩ := hp13
  obtain ⟨k13, hs13⟩ := ha13.ret_ex
  have I13 : Inv [] (fun _ => False) m m13 fr11.locals :=
    I12.call' (bits_keepsOut_of_keeps wr13.keeps (by omega) fun _ _ _ e => by cases e; omega) wr13.keeps.dead
      wr13.dead wr13.fresh wr13.next
  have nx13 := wr13.next
  let fr13 := fr12.next
  have st13 : program.step orc { mem := m13, made := k13, stack := [fr12], status := .ret none } =
      { mem := m13, made := k13, stack := [fr13], status := .running } :=
    step_resume (g := firstFn_2.name) (args := [.copy (.var 7), .copy (.var 3), .const 8])
      (by simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, firstFn_2])
  have v713 : Val m13 fr13 7 m10.next .ptr (.ptr ob6 0 0) :=
    (v712.of_keeps wr13.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have s413 : Slot m13 fr13 4 m5.next u64 := (s412.of_keeps wr13.keeps (by omega)).next
  have own13 : m13.Own ob6 := wr13.keeps.own ob6 (by omega) own12
  -- `live 8`; `first.data()` into it.
  have h8 : fr13.locals[8]? = some (N + 8) := by
    simp [fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, N]
  have st14 := step_live (P := program) (o := orc) (k := k13) (more := []) (fr := fr13) (m := m13) (ty := .ptr)
    (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]) h8
    (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  let m14 := (m13.endBlock (N + 8)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr14 : Frame := { fr13 with locals := fr13.locals.set 8 m13.next }.next
  have I14 : Inv [] (fun _ => False) m m14 fr14.locals := I13.live h8 _
  have e14 : ∀ b', b' ≠ N + 8 → b' ≠ m13.next → m14.blocks b' = m13.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have n14 : m14.next = m13.next + 1 := by simp [m14]
  have s814 : Slot m14 fr14 8 m13.next .ptr :=
    live_slot h8 (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  have v714 : Val m14 fr14 7 m10.next .ptr (.ptr ob6 0 0) := v713.live (by decide) (by omega) (by omega)
  have s414 : Slot m14 fr14 4 m5.next u64 := s413.live (by decide) (by omega) (by omega)
  have q14 : m14.blocks ob6 = m13.blocks ob6 := e14 _ (by omega) (by omega)
  have own14 : m14.Own ob6 := own13.of_block_eq q14
  have ev14 : m14.operands fr14 [.copy (.var 7)] = .ok (m14, [.ptr ob6 0 0]) := by
    simp only [Mem.operands, v714.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n15, r15, m15, hp15, ha15⟩ := call_rule (o := orc)
    (s := { mem := m14, made := k13, stack := [fr14], status := .running })
    (dest := some (.var 8)) (spanDataConstByte_correct (.ptr ob6 0 0) (.ptr b o 0) 8) rfl rfl
    (by simp [fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, dataFn_3])
    ev14 nf.2.2.1
    ⟨I14.fresh, rfl, own14.root.canRead 0, by rw [read_of_block_eq q14]; exact rd13,
      by rw [Mem.read_shift, read_of_block_eq q14]; exact rd13'⟩
  cases r15 with
  | trap => exact hp15.elim
  | unwind _ => exact hp15.elim
  | ret rv =>
  cases rv with
  | none => exact hp15.elim
  | some w =>
  obtain ⟨rfl, l15⟩ := hp15
  obtain ⟨k15, hs15⟩ := ha15.ret_ex
  have I15 : Inv [] (fun _ => False) m m15 fr14.locals :=
    I14.call' (KeepsOut.of_loads l15 (by omega)) l15.dead l15.gone l15.fresh l15.next
  have nx15 := l15.next
  obtain ⟨m16, hw16, v816, o16, n16, f16, a16⟩ := (s814.of_keeps (l15.keeps .null 0) (by omega)).store
    (v := .ptr b o 0) rfl
  have st16 : program.step orc { mem := m15, made := k15, stack := [fr14], status := .ret (some (.ptr b o 0)) } =
      { mem := m16, made := k15, stack := [fr14.next], status := .running } :=
    step_resume_some (g := dataFn_3.name) (args := [.copy (.var 7)])
      (by simp [fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, dataFn_3]) hw16
  have I16 : Inv [] (fun _ => False) m m16 fr14.locals :=
    I15.local_ (fun b' lt => o16 b' (by omega)) (f16 I15.fresh) a16 (by omega)
  -- `memcpy(&word, first.data(), 8)`.
  let fr15 := fr14.next
  have s416 : Slot m16 fr15 4 m5.next u64 :=
    ((s414.of_keeps (l15.keeps .null 0) (by omega)).of_block_eq (o16 _ (by omega))).next
  have locs15 : fr15.locals[4]? = some m5.next := by
    simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn]
  have ev16 : m16.operands fr15 [.addr 4, .copy (.var 8), .const 8] = .ok (m16, [.ptr m5.next 0 0, .ptr b o 0, .int 8]) := by
    have opa : m16.operand fr15 (.addr 4) = .ok (m16, .ptr m5.next 0 0) := by
      show (Res.ofOption fr15.locals[4]? >>= fun b => pure (m16, Value.ptr b 0 0)) = _
      rw [locs15]; rfl
    have v8 : Val m16 fr15 8 m13.next .ptr (.ptr b o 0) := v816.next
    exact bits_operands_cons opa (bits_operands_cons v8.operand (bits_operands_cons (operand_const 8) bits_operands_nil))
  have rd16 : ∀ off ty, m16.read (.ptr b off 0) ty = m.read (.ptr b off 0) ty := fun off ty =>
    I16.keeps.read b off 0 ty blt (fun h => h) fun _ h => by cases h
  have fs : o + 8 ≤ (m16.blocks b).size := by
    have := (Mem.read_bounds (by rw [rd16]; exact hx le8 7 (by decide))).2
    simp [MemTy.width] at this; omega
  obtain ⟨m17, hr17, cp, -, oth, -, same, -, can17, root17, own17, nx17⟩ := memcpy_ok (o := orc) (k := k15) (m := m16)
    (n := 8) (od := 0) (BoxInt.Mem.Root.canWrite s416.own.root 0)
    (I16.keeps.can b o 0 blt (fun h => h) (fun _ h => by cases h) crb) (by omega)
    (by rw [s416.size]; decide) fs
  have st17 : program.step orc { mem := m16, made := k15, stack := [fr15], status := .running } =
      { mem := m17, made := k15, stack := [fr15], status := .ret (some (.ptr m5.next 0 0)) } :=
    step_extern (dest := none)
      (by simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
      nf.1 rfl ev16 hr17
  have st18 : program.step orc { mem := m17, made := k15, stack := [fr15], status := .ret (some (.ptr m5.next 0 0)) } =
      { mem := m17, made := k15, stack := [fr15.next], status := .running } :=
    step_resume (g := "memcpy") (args := [.addr 4, .copy (.var 8), .const 8])
      (by simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn])
  have fresh17 : m17.Fresh := I16.fresh.extern hr17
  have K17 : KeepsOut m.next m16 m17 [] (fun _ => False) :=
    ⟨fun b' off t ty lt _ _ => oth b' off t ty (by omega), fun b' off t lt _ _ c => can17 b' off t (by omega) c,
     fun b' k' _ _ r => root17 b' k' r, fun b' _ _ o => own17 b' o, fun b' _ d => by rw [(same b').1]; exact d,
     fun b' _ => (same b').2.2⟩
  have I17 : Inv [] (fun _ => False) m m17 fr14.locals :=
    I16.call' K17 (fun b' _ d => by rw [(same b').1]; exact d) (fun b' le => fresh17 b' (by omega)) fresh17 (by omega)
  have v417 : Val m17 fr15.next 4 m5.next u64 (.int (word8 x)) := by
    refine ⟨⟨s416.loc, own17 _ s416.own, by rw [(same _).2.1]; exact s416.size⟩, ?_⟩
    have := cp 0 u64 0 (by decide)
    simp only [Nat.add_zero] at this
    rw [this, rd16]
    exact bits_read_word8 (hx le8)
  -- `dead 6`; the word returned.
  let fr16 := fr15.next
  have locs16 : fr16.locals[6]? = some ob6 := by
    simp [fr16, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, readWordFn, ob6]
  have st19 : program.step orc { mem := m17, made := k15, stack := [fr16], status := .running } =
      { mem := m17.endBlock ob6, made := k15, stack := [fr16.next], status := .running } :=
    step_stmt (st := .dead 6) (by simp [fr16, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3,
      fr2, fr1, fr, readWordFn]) (by simp) (by simp [Mem.exec, locs16])
  have I18 : Inv [] (fun _ => False) m (m17.endBlock ob6) fr14.locals := bits_inv_endBlock I17 (by omega)
  have v418 : Val (m17.endBlock ob6) fr16.next 4 m5.next u64 (.int (word8 x)) :=
    (v417.of_block_eq (Mem.endBlock_other _ (by omega))).next
  have st20 : program.step orc { mem := m17.endBlock ob6, made := k15, stack := [fr16.next], status := .running } =
      { mem := (m17.endBlock ob6).release fr16.next, made := k15, stack := [], status := .ret (some (.int (word8 x))) } :=
    step_ret' (by simp [fr16, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr,
      readWordFn]) v418.operand
  have R : BitsReach program orc (readWordFn.call m [.ptr b o 0, .int n] k) _ :=
    R12.trans ⟨n13, hs13⟩ |>.trans (BitsReach.one st13) |>.trans (BitsReach.one st14) |>.trans ⟨n15, hs15⟩
      |>.trans (BitsReach.one st16) |>.trans (BitsReach.one st17) |>.trans (BitsReach.one st18)
      |>.trans (BitsReach.one st19) |>.trans (BitsReach.one st20)
  obtain ⟨kF, freshF, deadF, nextF⟩ := I18.release (fr := fr16.next) rfl
  exact R.done (r := .ret (some (.int (word8 x)))) ⟨rfl, rfl⟩ ⟨le8, rfl, Loads.of_all kF.all freshF nextF deadF⟩

set_option maxHeartbeats 2000000 in
theorem load_correct (b o n : Nat) (x : Nat → Int) :
    Triple program loadFn (LoadPre b o n x) (LoadPost n x) := by
  intro orc m vs k ⟨fresh, hvs, nlt, alb, szb, crb, hx⟩
  subst hvs
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have acc : loadFn.accepts [.ptr b o 0, .int n] = true := by
    simp [Func.accepts, loadFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  have nf := bits_finds_read
  let N := m.next
  let mE := (m.allocLocals loadFn.locals [.ptr b o 0, .int n]).1
  let fr := entry loadFn m
  have nE : mE.next = N + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr b o 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (N + 1) u64 (.int n) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, the span by value.
  have h2 : fr.locals[2]? = some (N + 2) := by simp [fr, loadFn, N]
  have st1 : program.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size), made := k,
        stack := [{ fr with locals := fr.locals.set 2 mE.next }.next], status := .running } :=
    step_stmt (by simp [fr, loadFn]) (by simp) (exec_live h2 (by simp [fr, loadFn]))
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  let ob2 := mE.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have own1 : m1.Own ob2 := Mem.own_alloc_fresh _ _ _
  have sz1 : (m1.blocks ob2).size = 16 := size_fresh _ _ _
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr b o 0) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (N + 1) u64 (.int n) := v1.live (by decide) (by omega) (by omega)
  -- `live 3`; `&span` into it.
  have h3 : fr1.locals[3]? = some (N + 3) := by simp [fr1, fr, loadFn, N]
  have st2 := step_live (P := program) (o := orc) (k := k) (more := []) (fr := fr1) (m := m1) (ty := .ptr)
    (by simp [fr1, fr, loadFn]) h3 (by simp [fr1, fr, loadFn])
  let m2 := (m1.endBlock (N + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 3 m1.next }.next
  have I2 : Inv [] (fun _ => False) m m2 fr2.locals := I1.live h3 _
  have e2 : ∀ b', b' ≠ N + 3 → b' ≠ m1.next → m2.blocks b' = m1.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have n1 : m1.next = N + 6 := by simp [m1, nE]
  have s32 : Slot m2 fr2 3 m1.next .ptr := live_slot h3 (by simp [fr1, fr, loadFn])
  have v02 : Val m2 fr2 0 (N + 0) .ptr (.ptr b o 0) := v01.live (by decide) (by omega) (by omega)
  have v12 : Val m2 fr2 1 (N + 1) u64 (.int n) := v11.live (by decide) (by omega) (by omega)
  have own2 : m2.Own ob2 := own1.of_block_eq (e2 _ (by omega) (by omega))
  have sz2 : (m2.blocks ob2).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact sz1
  have locs2 : fr2.locals[2]? = some ob2 := by simp [fr2, fr1, fr, loadFn, ob2]
  have opa2 : m2.operand fr2 (.addr 2) = .ok (m2, .ptr ob2 0 0) := by
    show (Res.ofOption fr2.locals[2]? >>= fun b => pure (m2, Value.ptr b 0 0)) = _
    rw [locs2]; rfl
  obtain ⟨m3, hw3, v33, o3, n3, f3, a3⟩ := s32.store (v := .ptr ob2 0 0) rfl
  have st3 : program.step orc { mem := m2, made := k, stack := [fr2], status := .running } =
      { mem := m3, made := k, stack := [fr2.next], status := .running } :=
    step_stmt (by simp [fr2, fr1, fr, loadFn]) (by simp) (exec_assign (rvalue_use opa2) hw3)
  have I3 : Inv [] (fun _ => False) m m3 fr2.locals :=
    I2.local_ (fun b' lt => o3 b' (by omega)) (f3 I2.fresh) a3 (by omega)
  have own3 : m3.Own ob2 := own2.of_block_eq (o3 _ (by omega))
  -- `span.data_ = data`, `span.size_ = size`.
  let fr3 := fr2.next
  have v03 : Val m3 fr3 0 (N + 0) .ptr (.ptr b o 0) := (v02.of_block_eq (o3 _ (by omega))).next
  have v13 : Val m3 fr3 1 (N + 1) u64 (.int n) := (v12.of_block_eq (o3 _ (by omega))).next
  obtain ⟨m4, hw4, hs4, own4, rd4, sz4, n4, o4⟩ := bits_field_store (k := 0) (ty := .ptr) (v := .ptr b o 0) v33.next own3
    (by rw [o3 _ (by omega), sz2]; decide) rfl
  have st4 : program.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, loadFn]) (by simp) (exec_assign (rvalue_use v03.operand) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr2.locals :=
    I3.local_ (fun b' lt => o4 b' (by omega)) (I3.fresh.store hs4) (alive_store hs4) (by omega)
  let fr4 := fr3.next
  have v34 : Val m4 fr4 3 m1.next .ptr (.ptr ob2 0 0) := (v33.of_block_eq (o4 _ (by omega))).next.next
  have v14 : Val m4 fr4 1 (N + 1) u64 (.int n) := (v13.of_block_eq (o4 _ (by omega))).next
  obtain ⟨m5, hw5, hs5, own5, rd5, sz5, n5, o5⟩ := bits_field_store (k := 8) (ty := u64) (v := .int n) v34 own4
    (by rw [sz4, o3 _ (by omega), sz2]; decide) (bits_holds64 nlt)
  have st5 : program.step orc { mem := m4, made := k, stack := [fr4], status := .running } =
      { mem := m5, made := k, stack := [fr4.next], status := .running } :=
    step_stmt (by simp [fr4, fr3, fr2, fr1, fr, loadFn]) (by simp) (exec_assign (rvalue_use v14.operand) hw5)
  have I5 : Inv [] (fun _ => False) m m5 fr2.locals :=
    I4.local_ (fun b' lt => o5 b' (by omega)) (I4.fresh.store hs5) (alive_store hs5) (by omega)
  have rd5' : m5.read (.ptr ob2 0 0) .ptr = some (.ptr b o 0) := by
    rw [read_store_disjoint hs5 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact Or.inl (by decide))]; exact rd4
  have n5' : m5.next = N + 7 := by rw [n5, n4, n3]; simp [m2, n1]
  -- `live 4`; `readWord(span)` into it; returned.
  let fr5 := fr4.next
  have h4 : fr5.locals[4]? = some (N + 4) := by simp [fr5, fr4, fr3, fr2, fr1, fr, loadFn, N]
  have st6 := step_live (P := program) (o := orc) (k := k) (more := []) (fr := fr5) (m := m5) (ty := u64)
    (by simp [fr5, fr4, fr3, fr2, fr1, fr, loadFn]) h4 (by simp [fr5, fr4, fr3, fr2, fr1, fr, loadFn])
  let m6 := (m5.endBlock (N + 4)).alloc (Blk.fresh .«local» u64.width)
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 4 m5.next }.next
  have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I5.live h4 _
  have e6 : ∀ b', b' ≠ N + 4 → b' ≠ m5.next → m6.blocks b' = m5.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have n6 : m6.next = N + 8 := by simp [m6, n5']
  have s46 : Slot m6 fr6 4 m5.next u64 := live_slot h4 (by simp [fr5, fr4, fr3, fr2, fr1, fr, loadFn])
  have v36 : Val m6 fr6 3 m1.next .ptr (.ptr ob2 0 0) :=
    ((v34.of_block_eq (o5 _ (by omega))).next).live (by decide) (by omega) (by omega)
  have q6 : m6.blocks ob2 = m5.blocks ob2 := e6 _ (by omega) (by omega)
  have own6 : m6.Own ob2 := own5.of_block_eq q6
  have low6 : ∀ b', b' < N → m6.blocks b' = m.blocks b' := fun b' lt => by
    rw [e6 _ (by omega) (by omega), o5 _ (by omega), o4 _ (by omega), o3 _ (by omega), e2 _ (by omega) (by omega),
      Mem.alloc_other _ _ (by simp; omega), Mem.endBlock_other _ (by omega)]
    exact enter_low lt
  have ev6 : m6.operands fr6 [.copy (.«at» 3 0 .ptr), .copy (.«at» 3 8 u64)] = .ok (m6, [.ptr b o 0, .int n]) := by
    have r0 : m6.read (.ptr ob2 (0 + 0) 0) .ptr = some (.ptr b o 0) := by rw [read_of_block_eq q6]; exact rd5'
    have r8 : m6.read (.ptr ob2 (0 + 8) 0) u64 = some (.int n) := by rw [read_of_block_eq q6]; exact rd5
    exact bits_operands_cons (operand_at v36.loc v36.own v36.read (offset_in 0 own6.1 (by rw [q6, sz5, sz4, o3 _ (by omega), sz2]; decide))
      (load_own own6 r0))
      (bits_operands_cons (operand_at v36.loc v36.own v36.read (offset_in 8 own6.1 (by rw [q6, sz5, sz4, o3 _ (by omega), sz2]; decide))
        (load_own own6 r8)) bits_operands_nil)
  have pre6 : LoadPre b o n x m6 [.ptr b o 0, .int n] :=
    ⟨I6.fresh, rfl, nlt, by rw [low6 b blt]; exact alb, by rw [low6 b blt]; exact szb, canRead_of_block_eq (low6 b blt) crb,
      fun h r hr => by rw [read_of_block_eq (low6 b blt)]; exact hx h r hr⟩
  have R6 : BitsReach program orc (loadFn.call m [.ptr b o 0, .int n] k)
      { mem := m6, made := k, stack := [fr6], status := .running } :=
    (BitsReach.one (by rw [enter_call k acc]; exact st1)).trans (BitsReach.one st2) |>.trans (BitsReach.one st3)
      |>.trans (BitsReach.one st4) |>.trans (BitsReach.one st5) |>.trans (BitsReach.one st6)
  obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc)
    (s := { mem := m6, made := k, stack := [fr6], status := .running })
    (dest := some (.var 4)) (readWord_correct b o n x) rfl rfl
    (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, loadFn, readWordFn]) ev6 nf.2.2.2 pre6
  cases r7 with
  | unwind _ => exact hp7.elim
  | trap =>
    obtain ⟨lt8, ka⟩ := hp7
    have R : BitsReach program orc (loadFn.call m [.ptr b o 0, .int n] k) _ := R6.trans ⟨n7, rfl⟩
    exact R.done (r := .trap) ⟨ha7.2.1, ha7.2.2⟩ ⟨lt8, by rw [ha7.1]; exact I6.keeps.all.trans (ka.mono I6.next)⟩
  | ret rv =>
  cases rv with
  | none => exact hp7.elim
  | some w =>
  obtain ⟨le8, rfl, l7⟩ := hp7
  obtain ⟨k7, hs7⟩ := ha7.ret_ex
  have I7 : Inv [] (fun _ => False) m m7 fr6.locals :=
    I6.call' (KeepsOut.of_loads l7 (by omega)) l7.dead l7.gone l7.fresh l7.next
  obtain ⟨m8, hw8, v48, o8, n8, f8, a8⟩ := (s46.of_keeps (l7.keeps .null 0) (by omega)).store
    (v := .int (word8 x)) (bits_holds64 (word8_lt x))
  have st8 : program.step orc { mem := m7, made := k7, stack := [fr6], status := .ret (some (.int (word8 x))) } =
      { mem := m8, made := k7, stack := [fr6.next], status := .running } :=
    step_resume_some (g := readWordFn.name) (args := [.copy (.«at» 3 0 .ptr), .copy (.«at» 3 8 u64)])
      (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, loadFn, readWordFn]) hw8
  have I8 : Inv [] (fun _ => False) m m8 fr6.locals :=
    I7.local_ (fun b' lt => o8 b' (by have := l7.next; omega)) (f8 I7.fresh) a8 (by omega)
  have st9 : program.step orc { mem := m8, made := k7, stack := [fr6.next], status := .running } =
      { mem := m8.release fr6.next, made := k7, stack := [], status := .ret (some (.int (word8 x))) } :=
    step_ret' (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, loadFn]) v48.next.operand
  have R : BitsReach program orc (loadFn.call m [.ptr b o 0, .int n] k) _ :=
    R6.trans ⟨n7, hs7⟩ |>.trans (BitsReach.one st8) |>.trans (BitsReach.one st9)
  obtain ⟨kF, freshF, deadF, nextF⟩ := I8.release (fr := fr6.next) rfl
  exact R.done (r := .ret (some (.int (word8 x)))) ⟨rfl, rfl⟩ ⟨le8, rfl, Loads.of_all kF.all freshF nextF deadF⟩

end TbcHeap.Lowered.MapInt
