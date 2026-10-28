use super::LAYOUT;

/// The Swift oracle checks each SDK declaration against a literal with one
/// `check("name", actual, literal)` line; it must check exactly the literals
/// LAYOUT holds the mirrors to.
#[test]
fn swift_oracle_checks_the_same_literals() {
    let source = include_str!("../../Tests/RotorFSVerbsLayoutTests.swift");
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
    let mut rust: Vec<(&str, usize)> = LAYOUT
        .iter()
        .map(|&(name, _, literal)| (name, literal))
        .collect();
    swift.sort_unstable();
    rust.sort_unstable();
    assert_eq!(swift, rust);
}
