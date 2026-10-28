//! The layouts of Core's header records (Core/RotorFSCore.h). Rust is their
//! source: a module that mirrors records declares their layouts in one
//! `core_layout!` invocation, as literals, which the crate checks against the
//! mirrors when it compiles. The Swift layout oracle
//! (Tests/RotorFSCoreLayoutTests.swift) checks the header's declarations, as
//! Swift imports them, against the same literals, and layout_tests.rs keeps
//! the two lists equal. A test binary that compiles such a module from its
//! source compiles this file with it.

/// Declares the layouts of the header records a module mirrors: for each,
/// its header name, its mirror's type, its size and alignment, and each
/// member's offset, named as the header names the member and followed, where
/// the mirror spells the field otherwise, by the mirror's field. Each becomes
/// an entry of the module's `CORE_LAYOUT` as (name, the mirror's figure,
/// literal): the record's size by its name, its stride, which is its size, as
/// `record stride`, its alignment as `record align` and a member's offset as
/// `record.member`.
macro_rules! core_layout {
    ($($record:ident($mirror:ty): size $size:literal, align $align:literal {
        $($member:ident $(= $($field:ident).+)?: $offset:literal,)*
    })*) => {
        /// The layouts of the header records this module mirrors (layout.rs).
        pub(crate) const CORE_LAYOUT: &[(&str, usize, usize)] = &[$(
            (stringify!($record), ::std::mem::size_of::<$mirror>(), $size),
            (
                concat!(stringify!($record), " stride"),
                ::std::mem::size_of::<$mirror>(),
                $size,
            ),
            (
                concat!(stringify!($record), " align"),
                ::std::mem::align_of::<$mirror>(),
                $align,
            ),
            $((
                concat!(stringify!($record), ".", stringify!($member)),
                core_layout!(@offset $mirror, $member $(, $($field).+)?),
                $offset,
            ),)*
        )*];
        const _: () = crate::layout::check(CORE_LAYOUT);
    };
    (@offset $mirror:ty, $member:ident) => {
        ::std::mem::offset_of!($mirror, $member)
    };
    (@offset $mirror:ty, $member:ident, $($field:ident).+) => {
        ::std::mem::offset_of!($mirror, $($field).+)
    };
}

/// Fails the build, naming the entry, unless each entry's figure is its
/// literal.
pub(crate) const fn check(layout: &[(&str, usize, usize)]) {
    let mut index = 0;
    while index < layout.len() {
        let (name, mirror, literal) = layout[index];
        if mirror != literal {
            panic!("{}", name);
        }
        index += 1;
    }
}
