//! The layouts layout.rs holds Rust's mirrors to, against Core's header and
//! the Swift layout oracle (Tests/RotorFSCoreLayoutTests.swift): every record
//! the header declares has a layout with an offset for each of its members,
//! and the oracle checks exactly the literals the mirrors are held to.
use crate::header_tests::uncommented;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
};

/// Every module's layouts, as (name, literal).
fn rust() -> Vec<(&'static str, usize)> {
    [
        crate::broker::CORE_LAYOUT,
        crate::channel::CORE_LAYOUT,
        crate::file_record::CORE_LAYOUT,
        crate::link_client::CORE_LAYOUT,
        crate::mount::CORE_LAYOUT,
        crate::namespace::CORE_LAYOUT,
        crate::peer_proof::CORE_LAYOUT,
        crate::protocol::CORE_LAYOUT,
        crate::read_profile::CORE_LAYOUT,
        crate::read_report::CORE_LAYOUT,
        crate::reader::CORE_LAYOUT,
        crate::reader::metadata::CORE_LAYOUT,
        crate::reader::read_operations::CORE_LAYOUT,
        crate::region::CORE_LAYOUT,
        crate::relay::CORE_LAYOUT,
        crate::route_probe::CORE_LAYOUT,
        crate::server::CORE_LAYOUT,
        crate::synthetic::CORE_LAYOUT,
        crate::telemetry::CORE_LAYOUT,
        crate::volume::CORE_LAYOUT,
        crate::volume::BACKEND_LAYOUT,
        crate::volume::NAMES_LAYOUT,
        crate::volume::READS_LAYOUT,
        crate::write_profile::CORE_LAYOUT,
    ]
    .into_iter()
    .flatten()
    .map(|&(name, _, literal)| (name, literal))
    .collect()
}

/// The members Swift imports no declaration of, which only Rust checks:
/// RotorFSMetadataState's _Atomic members.
const UNIMPORTED: [&str; 4] = [
    "RotorFSMetadataState.activeHandle",
    "RotorFSMetadataState.fileSize",
    "RotorFSMetadataState.caseFormat",
    "RotorFSMetadataState.writable",
];

/// The records the header declares, each `typedef struct { ... } Name;` and
/// each `struct Name { ... };`, with the names of their members.
fn header_records(text: &str) -> BTreeMap<String, Vec<String>> {
    let text = uncommented(text);
    let mut records = BTreeMap::new();
    let mut rest = text.as_str();
    while let Some(at) = rest.find("struct") {
        let typedef = rest[..at].trim_end().ends_with("typedef");
        rest = &rest[at + "struct".len()..];
        let Some(open) = rest.find(['{', ';']) else {
            break;
        };
        if rest.as_bytes()[open] == b';' {
            continue;
        }
        let tag = rest[..open].replace("__attribute__((packed))", "");
        let mut depth = 0;
        let close = rest
            .char_indices()
            .skip(open)
            .find(|&(_, character)| {
                depth += match character {
                    '{' => 1,
                    '}' => -1,
                    _ => 0,
                };
                depth == 0
            })
            .map(|(index, _)| index)
            .expect("unterminated struct");
        let name = if typedef {
            rest[close + 1..]
                .split(';')
                .next()
                .unwrap()
                .trim()
                .to_string()
        } else {
            tag.trim().to_string()
        };
        records.insert(name, members(&rest[open + 1..close]));
        rest = &rest[close + 1..];
    }
    records
}

/// A record body's member names, in order: each declarator's, across lists
/// such as `uint64_t a, b;`, and a function pointer's `(*name)`.
fn members(body: &str) -> Vec<String> {
    let mut names = Vec::new();
    for declaration in outside_brackets(body, ';') {
        if declaration.trim().is_empty() {
            continue;
        }
        for declarator in outside_brackets(declaration, ',') {
            let name = match declarator.find("(*") {
                Some(at) => declarator[at + 2..].split(')').next().unwrap(),
                None => declarator.split('[').next().unwrap(),
            };
            let name = name
                .trim_end()
                .rsplit(|character: char| !(character.is_ascii_alphanumeric() || character == '_'))
                .next()
                .unwrap();
            assert!(!name.is_empty(), "unreadable member: {declarator}");
            names.push(name.to_string());
        }
    }
    names
}

/// `text` split at each `separator` outside parentheses, brackets and braces.
fn outside_brackets(text: &str, separator: char) -> Vec<&str> {
    let mut parts = Vec::new();
    let (mut depth, mut start) = (0, 0);
    for (index, character) in text.char_indices() {
        match character {
            '(' | '[' | '{' => depth += 1,
            ')' | ']' | '}' => depth -= 1,
            _ if character == separator && depth == 0 => {
                parts.push(&text[start..index]);
                start = index + 1;
            }
            _ => {}
        }
    }
    parts.push(&text[start..]);
    parts
}

/// Every record the header declares has a layout, and no other record does.
#[test]
fn every_header_record_has_a_layout() {
    let header = header_records(&header_text());
    let rust: BTreeSet<String> = rust()
        .into_iter()
        .filter(|(name, _)| !name.contains(['.', ' ']))
        .map(|(name, _)| name.to_string())
        .collect();
    assert_eq!(header.into_keys().collect::<BTreeSet<_>>(), rust);
}

/// Every member the header declares has an offset in its record's layout,
/// _Atomic members included, and no other member does: a member added to or
/// dropped from the header fails here until its literal is listed or
/// removed, which the Swift oracle then checks too.
#[test]
fn every_header_member_has_an_offset() {
    let header: BTreeSet<String> = header_records(&header_text())
        .into_iter()
        .flat_map(|(record, members)| {
            members
                .into_iter()
                .map(move |member| format!("{record}.{member}"))
        })
        .collect();
    let rust: BTreeSet<String> = rust()
        .into_iter()
        .filter(|(name, _)| name.contains('.'))
        .map(|(name, _)| name.to_string())
        .collect();
    let unlisted: Vec<_> = header.difference(&rust).collect();
    let undeclared: Vec<_> = rust.difference(&header).collect();
    assert!(
        unlisted.is_empty() && undeclared.is_empty(),
        "header members with no offset: {unlisted:?}; offsets of no header member: {undeclared:?}"
    );
}

fn header_text() -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../Core/RotorFSCore.h");
    fs::read_to_string(path).unwrap()
}

/// The Swift oracle checks each record with one `check("name", actual,
/// literal)` line; it must check exactly the literals the mirrors are held
/// to, but the members it cannot import.
#[test]
fn swift_oracle_checks_the_same_literals() {
    let source = include_str!("../../Tests/RotorFSCoreLayoutTests.swift");
    let mut swift: Vec<(&str, usize)> = source
        .lines()
        .filter(|line| line.trim_start().starts_with("check(\""))
        .map(|line| {
            let parsed = line
                .trim()
                .strip_prefix("check(\"")
                .and_then(|rest| rest.split_once('"'))
                .and_then(|(name, rest)| {
                    let literal = rest.strip_suffix(')')?.rsplit_once(", ")?.1;
                    Some((name, literal.parse().ok()?))
                });
            parsed.unwrap_or_else(|| panic!("unreadable oracle line: {line}"))
        })
        .collect();
    let mut rust = rust();
    for name in UNIMPORTED {
        assert!(
            rust.iter().any(|&(entry, _)| entry == name),
            "{name} is in no layout"
        );
    }
    rust.retain(|(name, _)| !UNIMPORTED.contains(name));
    swift.sort_unstable();
    rust.sort_unstable();
    assert_eq!(swift, rust);
}

/// The record reader itself: a typedef'd struct by its typedef name, a tagged
/// one by its tag, packed or nested, and no forward declaration or comment;
/// each with its members, from lists, arrays, pointers, atomics and function
/// pointers.
#[test]
fn header_records_are_read() {
    let text = "typedef struct Opaque Opaque;\n/* typedef struct { int a; } Hidden; */\n\
         typedef struct __attribute__((packed)) { struct { int b; } inner; } Packed;\n\
         struct Tagged { int c; };\ntypedef struct { void (*f)(int); } Table;\n\
         typedef struct {\n    uint64_t d, e; // a comment, f;\n    uint8_t g[16], *h, i[X - 1][Y];\n\
         _Atomic bool j;\n    const char *(*k)(void *, char l[65]);\n} Members;\n";
    let records = header_records(text);
    let read: Vec<(&str, Vec<&str>)> = records
        .iter()
        .map(|(name, members)| (name.as_str(), members.iter().map(String::as_str).collect()))
        .collect();
    assert_eq!(
        read,
        [
            ("Members", vec!["d", "e", "g", "h", "i", "j", "k"]),
            ("Packed", vec!["inner"]),
            ("Table", vec!["f"]),
            ("Tagged", vec!["c"]),
        ]
    );
}
