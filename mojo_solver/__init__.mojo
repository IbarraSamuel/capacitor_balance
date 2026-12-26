"""Shared pure-Mojo solver package for 3-phase (A, B, C) Capacitor Bank Balancing."""

from .core import (
    DEFAULT_GENERATION_LENGTH,
    DEFAULT_ITERATIONS,
    DEFAULT_PARALLEL,
    DEFAULT_SERIES,
    NUM_PHASES,
    TARGET_EPS,
    BalanceResult,
    BankConfig,
    Rng,
    SolveResult,
    compute_fitness,
    evaluate_exact,
    fitness_from_group_sums,
    run_fast_solver,
    run_ga,
    solve_residual_balance,
)
