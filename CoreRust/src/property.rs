//! How the property tests run: `cases` cases drawn from one fixed seed with
//! one generator, under limits written out here, and no failure files, so a
//! run depends on the code alone and never on the PROPTEST_* variables. A
//! failure still shrinks to a smallest case, which belongs in a fixed test
//! beside the property.
use proptest::{
    strategy::Strategy,
    test_runner::{Config, RngAlgorithm, RngSeed, TestCaseResult, TestRunner},
};

/// Runs `test` on `cases` values of `strategy`, and panics with the smallest
/// failing value. It drives a TestRunner itself, since the proptest! macro
/// lays the PROPTEST_* variables over any configuration it is given, and it
/// names every field of the runner's configuration that they set. Outside
/// the runner only a collection drawn without a size reads one of them, and
/// every property gives its collections a size.
pub(crate) fn check<S: Strategy>(
    cases: u32,
    strategy: S,
    test: impl Fn(S::Value) -> TestCaseResult,
) {
    let config = Config {
        cases,
        max_local_rejects: 65_536,
        max_global_rejects: 1024,
        max_flat_map_regens: 1_000_000,
        max_shrink_time: 0,
        max_shrink_iters: u32::MAX,
        verbose: 0,
        failure_persistence: None,
        rng_algorithm: RngAlgorithm::ChaCha,
        rng_seed: RngSeed::Fixed(0x524f_544f_5246_5331),
        ..Config::default()
    };
    if let Err(failure) = TestRunner::new(config).run(&strategy, test) {
        panic!("{failure}");
    }
}

/// Test functions written as proptest! writes them, `fn name(value in
/// strategy, ...) { body }`, after the number of cases each runs, which run
/// through `check`.
macro_rules! properties {
    (
        cases = $cases:expr;
        $(
            $(#[$meta:meta])*
            fn $name:ident($($value:pat in $strategy:expr),+ $(,)?) $body:block
        )*
    ) => {
        $(
            $(#[$meta])*
            fn $name() {
                $crate::property::check($cases, ($($strategy,)+), |($($value,)+)| {
                    $body
                    Ok(())
                });
            }
        )*
    };
}
pub(crate) use properties;
