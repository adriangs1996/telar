/-!
# Triangular numbers visit every residue of a power of two

`ds::Map` probes at triangular strides: its `i`-th group starts `width · tri i` slots past the first,
`tri i = 0 + 1 + … + i`. `tri_surj` proves that `tri i % 2^n`, for `i < 2^n`, takes every value
below `2^n`, so a table of `2^n` groups is visited whole within `2^n` probes.

The proof: two indices `a < b < 2^n` with `tri a ≡ tri b (mod 2^n)` would make `2^(n+1)` divide
`(b - a) · (a + b + 1)`, whose factors have one odd; the other is then a multiple of `2^(n+1)`, and
both lie strictly between 0 and `2^(n+1)`. A map injective from `[0, N)` into itself is onto it.
-/

namespace TbcDs

def tri : Nat → Nat
  | 0 => 0
  | i + 1 => tri i + (i + 1)

theorem two_tri (i : Nat) : 2 * tri i = i * (i + 1) := by
  induction i with
  | zero => rfl
  | succ i ih =>
    simp only [tri, Nat.mul_add, ih, Nat.add_mul, Nat.mul_one, Nat.one_mul]
    omega

theorem tri_mono {a b : Nat} (h : a ≤ b) : tri a ≤ tri b := by
  induction h with
  | refl => exact Nat.le_refl _
  | step _ ih => simp only [tri]; omega

/-- Twice the distance between two triangular numbers. -/
theorem two_tri_sub {a b : Nat} (h : a ≤ b) : 2 * (tri b - tri a) = (b - a) * (a + b + 1) := by
  have hb := two_tri b
  have ha := two_tri a
  have hm := tri_mono h
  obtain ⟨d, rfl⟩ := Nat.exists_eq_add_of_le h
  have e : (a + d) * (a + d + 1) = a * (a + 1) + d * (a + (a + d) + 1) := by
    simp only [Nat.add_mul, Nat.mul_add, Nat.mul_one, Nat.mul_comm d a]
    omega
  rw [Nat.add_sub_cancel_left, Nat.mul_sub, hb, ha, e]
  omega

/-- An odd factor does not hold any power of two. -/
theorem pow_dvd_of_odd {x y : Nat} (hx : x % 2 = 1) : ∀ m, 2 ^ m ∣ x * y → 2 ^ m ∣ y := by
  intro m
  induction m generalizing y with
  | zero => intro _; exact Nat.one_dvd _
  | succ m ih =>
    intro h
    have h2 : 2 ∣ x * y := Nat.dvd_trans (Nat.dvd_mul_left 2 (2 ^ m)) (by rw [← Nat.pow_succ]; exact h)
    have hy : y % 2 = 0 := by
      have := Nat.mod_eq_zero_of_dvd h2
      rw [Nat.mul_mod, hx, Nat.one_mul, Nat.mod_mod] at this
      exact this
    obtain ⟨z, rfl⟩ : ∃ z, y = 2 * z := ⟨y / 2, by omega⟩
    have hz : 2 ^ m ∣ x * z := by
      rw [Nat.pow_succ, show x * (2 * z) = (x * z) * 2 by rw [Nat.mul_left_comm, Nat.mul_comm]] at h
      exact Nat.dvd_of_mul_dvd_mul_right (by decide) h
    rw [Nat.pow_succ, Nat.mul_comm]
    exact Nat.mul_dvd_mul_left 2 (ih hz)

theorem tri_inj {n a b : Nat} (hab : a < b) (hb : b < 2 ^ n) (h : tri a % 2 ^ n = tri b % 2 ^ n) : False := by
  have hm := tri_mono (Nat.le_of_lt hab)
  have hd : 2 ^ n ∣ tri b - tri a := Nat.dvd_of_mod_eq_zero (Nat.sub_mod_eq_zero_of_mod_eq h.symm)
  have h2 : 2 ^ (n + 1) ∣ (b - a) * (a + b + 1) := by
    rw [← two_tri_sub (Nat.le_of_lt hab), Nat.pow_succ, Nat.mul_comm (2 ^ n)]
    exact Nat.mul_dvd_mul_left 2 hd
  have hp : 2 ^ (n + 1) = 2 * 2 ^ n := by rw [Nat.pow_succ, Nat.mul_comm]
  by_cases odd : (b - a) % 2 = 1
  · have := Nat.le_of_dvd (by omega) (pow_dvd_of_odd odd _ h2)
    omega
  · have h2' : 2 ^ (n + 1) ∣ (a + b + 1) * (b - a) := by rw [Nat.mul_comm]; exact h2
    have := Nat.le_of_dvd (by omega) (pow_dvd_of_odd (by omega) _ h2')
    omega

/-- A map from `[0, N)` into itself that is one-to-one there is onto it. -/
theorem surj_of_inj : ∀ (N : Nat) (f : Nat → Nat), (∀ i < N, f i < N) →
    (∀ i < N, ∀ j < N, f i = f j → i = j) → ∀ r < N, ∃ i < N, f i = r := by
  intro N
  induction N with
  | zero => intro _ _ _ r hr; omega
  | succ N ih =>
    intro f hf inj
    -- On `[0, N)`, send the index that `f` maps to `N` where `f` maps `N` instead.
    let g := fun i => if f i = N then f N else f i
    have hg : ∀ i < N, g i < N := by
      intro i hi
      simp only [g]
      split
      · have := hf N (by omega)
        have : f N ≠ N := fun e => absurd (inj i (by omega) N (by omega) (by omega)) (by omega)
        omega
      · have := hf i (by omega); omega
    have ginj : ∀ i < N, ∀ j < N, g i = g j → i = j := by
      intro i hi j hj e
      simp only [g] at e
      split at e <;> split at e
      · exact inj i (by omega) j (by omega) (by omega)
      · exact absurd (inj N (by omega) j (by omega) e) (by omega)
      · exact absurd (inj i (by omega) N (by omega) e) (by omega)
      · exact inj i (by omega) j (by omega) e
    have onto := ih g hg ginj
    intro r hr
    by_cases top : r = N
    · by_cases some : ∃ i < N, f i = N
      · obtain ⟨i, hi, e⟩ := some
        exact ⟨i, by omega, by rw [e, top]⟩
      · refine ⟨N, by omega, ?_⟩
        have hfN := hf N (by omega)
        by_cases fN : f N = N
        · rw [fN, top]
        · obtain ⟨i, hi, e⟩ := onto (f N) (by omega)
          simp only [g] at e
          split at e
          · exact absurd ⟨i, hi, by assumption⟩ some
          · exact absurd (inj i (by omega) N (by omega) e) (by omega)
    · obtain ⟨i, hi, e⟩ := onto r (by omega)
      simp only [g] at e
      split at e
      · exact ⟨N, by omega, e⟩
      · exact ⟨i, by omega, e⟩

/-- **Every residue below `2^n` is a triangular number's, of an index below `2^n`.** -/
theorem tri_surj (n : Nat) : ∀ r < 2 ^ n, ∃ i < 2 ^ n, tri i % 2 ^ n = r := by
  apply surj_of_inj (2 ^ n) (fun i => tri i % 2 ^ n)
  · intro i _; exact Nat.mod_lt _ (Nat.two_pow_pos n)
  · intro i hi j hj e
    rcases Nat.lt_trichotomy i j with lt | eq | gt
    · exact absurd (tri_inj lt hj e) id
    · exact eq
    · exact absurd (tri_inj gt hi e.symm) id

end TbcDs
