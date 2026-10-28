//! The values Core's header repeats for Swift. Rust is their source: a module
//! declares the values it owns in one `header_constants!` invocation, and
//! header_tests.rs holds the header to every module's list. A test binary
//! that compiles such a module from its source compiles this file with it.

/// Declares each value as a constant of the C type the header gives it:
/// `c_int` for a case of an enum with no fixed type, the fixed type
/// otherwise, `&str` for a string. Swift may be a value's only reader, so
/// none of them is dead code. In tests the module also lists them, as name,
/// type and value, for the header test.
macro_rules! header_constants {
    ($($(#[$attribute:meta])* $name:ident: $ty:ty = $value:expr;)*) => {
        $(
            $(#[$attribute])*
            #[allow(dead_code, non_upper_case_globals)]
            pub const $name: $ty = $value;
        )*
        #[cfg(test)]
        #[allow(dead_code)]
        pub(crate) fn header_constants() -> Vec<(&'static str, &'static str, String)> {
            vec![$((stringify!($name), stringify!($ty), format!("{:?}", $name))),*]
        }
    };
}
