import ci_dst

pub fn the_ci_loop_keeps_its_invariants_over_many_seeds_test() {
  assert ci_dst.sweep(1, 300, 96) == 0
}

pub fn one_long_schedule_heals_test() {
  assert ci_dst.run(20_261_129, 1024) == []
}
