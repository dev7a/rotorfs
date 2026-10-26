//! The volume's name policy as a name crosses between FSKit, the namespace
//! and the share: the key a server's spelling is published under, byte for
//! byte and with today's single byte-order-mark rule; the text FSKit hands
//! over and the names and paths it may make; symbolic link targets; the
//! kinds and modes of new items; the link count an unlink leaves; and the
//! span of a listing's cookies.
use super::*;

const MARK: &str = "\u{feff}";
const FILE: u32 = protocol::TLShareItemTypeFile as u32;
const DIRECTORY: u32 = protocol::TLShareItemTypeDirectory as u32;
const SYMLINK: u32 = protocol::TLShareItemTypeSymlink as u32;

#[test]
fn canonical_keys_keep_the_servers_spelling() {
    // Case and normalization are the server's: neither is folded.
    assert_eq!(canonical_key(b"Mixed"), Some("Mixed"));
    assert_eq!(canonical_key("RÉSUMÉ".as_bytes()), Some("RÉSUMÉ"));
    let decomposed = "Re\u{301}sume\u{301}";
    assert_eq!(canonical_key(decomposed.as_bytes()), Some(decomposed));
    assert_eq!(canonical_key("Résumé".as_bytes()), Some("Résumé"));
}

#[test]
fn canonical_keys_drop_one_leading_byte_order_mark() {
    assert_eq!(canonical_key(format!("{MARK}a").as_bytes()), Some("a"));
    // NSString drops exactly one mark: a second stays part of the name, as
    // does a mark anywhere else.
    let doubled = format!("{MARK}{MARK}a");
    assert_eq!(
        canonical_key(doubled.as_bytes()),
        Some(&format!("{MARK}a")[..])
    );
    let trailing = format!("a{MARK}");
    assert_eq!(canonical_key(trailing.as_bytes()), Some(&trailing[..]));
    // A spelling that is "." or ".." once its mark goes, or nothing at all,
    // names no entry: the volume refuses it as a protocol error.
    for name in [
        format!("{MARK}."),
        format!("{MARK}.."),
        MARK.to_owned(),
        String::new(),
        ".".to_owned(),
        "..".to_owned(),
    ] {
        assert_eq!(canonical_key(name.as_bytes()), None, "{name:?}");
    }
}

#[test]
fn canonical_keys_name_one_component_within_the_limit() {
    for bytes in [
        &b"a/b"[..],
        b"/",
        b"a\0b",
        b"\xff",
        b"\xef\xbb",
        b"\xef\xbb\xbf\xff",
    ] {
        assert_eq!(canonical_key(bytes), None, "{bytes:?}");
    }
    let longest = "n".repeat(protocol::NAME_MAX as usize);
    assert_eq!(canonical_key(longest.as_bytes()), Some(&longest[..]));
    assert_eq!(canonical_key(format!("{longest}n").as_bytes()), None);
    // The limit counts the name's bytes once the mark is gone.
    let marked = format!("{MARK}{longest}");
    assert_eq!(canonical_key(marked.as_bytes()), Some(&longest[..]));
    let wide = "é".repeat(protocol::NAME_MAX as usize / 2);
    assert_eq!(canonical_key(wide.as_bytes()), Some(&wide[..]));
    assert_eq!(canonical_key(format!("{wide}é").as_bytes()), None);
}

#[test]
fn native_text_is_bounded_utf8_with_its_marks() {
    assert_eq!(limited_text(b"", 0), Some(""));
    let name = "n".repeat(protocol::NAME_MAX as usize);
    assert_eq!(
        limited_text(name.as_bytes(), protocol::NAME_MAX as usize),
        Some(&name[..])
    );
    assert_eq!(
        limited_text(format!("{name}n").as_bytes(), protocol::NAME_MAX as usize),
        None
    );
    assert_eq!(limited_text(b"a\xffb", protocol::NAME_MAX as usize), None);
    // A name FSKit hands over keeps a leading mark: it is the name's text.
    let marked = format!("{MARK}a");
    assert_eq!(
        limited_text(marked.as_bytes(), protocol::NAME_MAX as usize),
        Some(&marked[..])
    );
    let limit = protocol::TLShareMaximumSymlinkBytes as usize;
    let target = "t".repeat(limit);
    assert_eq!(limited_text(target.as_bytes(), limit), Some(&target[..]));
    assert_eq!(limited_text(format!("{target}t").as_bytes(), limit), None);
}

#[test]
fn names_a_caller_gives_are_single_components() {
    // Lookup resolves "." and ".." in the volume itself; every other use of
    // a caller's name sends it to the share, which these must be. A mark
    // makes either an ordinary name, which the share is asked for.
    let (marked_dot, marked_dots) = (format!("{MARK}."), format!("{MARK}.."));
    for name in [
        "a",
        "Mixed",
        "é",
        " ",
        "..a",
        "a.",
        "...",
        marked_dot.as_str(),
        marked_dots.as_str(),
    ] {
        assert!(valid_name(name), "{name:?}");
    }
    for name in ["", ".", "..", "a/b", "/", "a\0b"] {
        assert!(!valid_name(name), "{name:?}");
    }
    let longest = "n".repeat(protocol::NAME_MAX as usize);
    assert!(valid_name(&longest));
    assert!(!valid_name(&format!("{longest}n")));
}

#[test]
fn child_paths_join_under_their_parent() {
    assert_eq!(child_of(String::new(), "a"), Ok("a".to_owned()));
    assert_eq!(child_of("d".to_owned(), "a"), Ok("d/a".to_owned()));
    assert_eq!(child_of("d/e".to_owned(), "a"), Ok("d/e/a".to_owned()));
    // A marked name is sent as it was given.
    assert_eq!(
        child_of("d".to_owned(), &format!("{MARK}a")),
        Ok(format!("d/{MARK}a"))
    );
}

#[test]
fn child_paths_stop_at_the_protocols_limit() {
    let limit = protocol::TLShareMaximumPathBytes as usize;
    let parent = "p".repeat(limit - 2);
    assert_eq!(
        child_of(parent.clone(), "a").map(|path| path.len()),
        Ok(limit)
    );
    assert_eq!(child_of(parent, "ab"), Err(libc::ENAMETOOLONG));
    let deep = "p".repeat(limit);
    assert_eq!(child_of(deep, "a"), Err(libc::ENAMETOOLONG));
}

#[test]
fn symbolic_link_targets_are_text_without_nul() {
    for target in ["t", "../a/b", "/absolute", " ", MARK] {
        assert!(valid_target(target), "{target:?}");
    }
    assert!(!valid_target(""));
    assert!(!valid_target("a\0b"));
    assert!(!valid_target("\0"));
}

#[test]
fn new_items_are_files_directories_or_links() {
    for kind in [FILE, DIRECTORY, SYMLINK] {
        assert!(creatable(kind), "{kind}");
    }
    for kind in [0, SYMLINK + 1, u32::MAX] {
        assert!(!creatable(kind), "{kind}");
    }
    assert_eq!(default_mode(DIRECTORY), 0o755);
    assert_eq!(default_mode(FILE), 0o644);
    assert_eq!(default_mode(SYMLINK), 0o644);
}

#[test]
fn an_unlink_leaves_one_link_fewer_and_a_directory_none() {
    assert_eq!(unlinked(FILE, 2), 1);
    assert_eq!(unlinked(FILE, 1), 0);
    assert_eq!(unlinked(FILE, 0), 0);
    assert_eq!(unlinked(SYMLINK, 3), 2);
    assert_eq!(unlinked(DIRECTORY, 3), 0);
    assert_eq!(unlinked(DIRECTORY, 0), 0);
}

#[test]
fn listing_cookies_span_the_dot_entries_and_the_names() {
    // Without attributes, "." and ".." lead the names.
    assert_eq!(listing_span(3, false, 0, 0), Some((2, 5)));
    assert_eq!(listing_span(3, true, 0, 0), Some((0, 3)));
    // A later cookie continues the packing its verifier names, up to the
    // end and never past it; any cookie but the first needs a verifier.
    assert_eq!(listing_span(3, false, 1, 0), None);
    assert_eq!(listing_span(3, false, 2, 0), None);
    assert_eq!(listing_span(3, false, 5, 7), Some((2, 5)));
    assert_eq!(listing_span(3, false, 6, 7), None);
    assert_eq!(listing_span(0, true, 0, 0), Some((0, 0)));
    assert_eq!(listing_span(0, true, 1, 9), None);
    // A count the cookies cannot carry is stale too.
    assert_eq!(listing_span(usize::MAX, false, 0, 0), None);
    assert_eq!(listing_span(usize::MAX, true, 0, 0), Some((0, u64::MAX)));
}
