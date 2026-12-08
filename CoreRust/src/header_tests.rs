//! Core's header, Core/RotorFSCore.h, against the values Rust declares for
//! Swift (header.rs). This test reads the header's text, with no C compiler,
//! and checks that each constant it declares, as a `#define` or an enum case,
//! is a Rust constant of the same name, C type and value, and that each Rust
//! constant declared for Swift is in the header.
use std::{collections::BTreeMap, fs, path::Path, process::Command};

/// One constant a module declares for the header: its name, its Rust type as
/// written, such as `c_int`, and its value as `{:?}` prints it.
type Constant = (&'static str, &'static str, String);

/// Every module's constants for the header.
fn rust() -> Vec<Constant> {
    [
        crate::broker::header_constants(),
        crate::protocol::header_constants(),
        crate::region::header_constants(),
        crate::server::header_constants(),
        crate::volume::header_constants(),
    ]
    .into_iter()
    .flatten()
    .collect()
}

/// The Rust spelling of each C type a header constant can have.
fn rust_type(c: &str) -> Option<&'static str> {
    Some(match c {
        "int" => "c_int",
        "unsigned int" => "c_uint",
        "uint32_t" => "u32",
        "string" => "&str",
        _ => return None,
    })
}

/// The range of each integer type a header constant can have.
fn fits(ty: &str, value: i128) -> bool {
    match ty {
        "int" => i32::try_from(value).is_ok(),
        "unsigned int" | "uint32_t" => u32::try_from(value).is_ok(),
        _ => false,
    }
}

/// A constant as the header declares it, before evaluation.
struct Declared {
    /// The C type: an enum's fixed type, `int` for an enum without one,
    /// `int` or `unsigned int` for an integer `#define`, `string` for a
    /// string `#define`.
    ty: String,
    expression: Expression,
}
enum Expression {
    Text(String),
    Integer(String),
    /// An enum case without an initializer: one more than the case before
    /// it, or 0 for the first case.
    Next(Option<String>),
}

/// The text with each comment replaced by a space; string and character
/// literals are kept whole.
pub(crate) fn uncommented(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut index = 0;
    while index < bytes.len() {
        let rest = &text[index..];
        if rest.starts_with("/*") {
            out.push(' ');
            index += rest.find("*/").expect("unterminated comment") + 2;
        } else if rest.starts_with("//") {
            index += rest.find('\n').unwrap_or(rest.len());
        } else if bytes[index] == b'"' || bytes[index] == b'\'' {
            let quote = bytes[index];
            let mut end = index + 1;
            while bytes[end] != quote {
                end += if bytes[end] == b'\\' { 2 } else { 1 };
            }
            out.push_str(&text[index..=end]);
            index = end + 1;
        } else {
            let character = rest.chars().next().unwrap();
            out.push(character);
            index += character.len_utf8();
        }
    }
    out
}

fn identifier(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_'
}

/// The positions where `word` stands alone in `text`.
fn words<'a>(text: &'a str, word: &'a str) -> impl Iterator<Item = usize> + 'a {
    text.match_indices(word)
        .map(|(at, _)| at)
        .filter(move |&at| {
            let bytes = text.as_bytes();
            (at == 0 || !identifier(bytes[at - 1]))
                && bytes.get(at + word.len()).is_none_or(|&b| !identifier(b))
        })
}

/// The constants a header's text declares.
fn header(text: &str) -> BTreeMap<String, Declared> {
    let mut declared = BTreeMap::new();
    let mut declare = |name: &str, constant: Declared| {
        if declared.insert(name.to_string(), constant).is_some() {
            panic!("{name} is declared twice");
        }
    };
    let text = uncommented(text);
    for line in text.lines() {
        let Some(rest) = line.trim_start().strip_prefix('#') else {
            continue;
        };
        let Some(rest) = rest.trim_start().strip_prefix("define") else {
            continue;
        };
        let rest = rest.trim();
        let end = rest
            .bytes()
            .position(|b| !identifier(b))
            .unwrap_or(rest.len());
        let (name, value) = (&rest[..end], rest[end..].trim());
        // An include guard has no value, and a macro with parameters is
        // no constant.
        if value.is_empty() || rest[end..].starts_with('(') {
            continue;
        }
        let (ty, expression) = match value.strip_prefix('"') {
            Some(text) => {
                let text = text.strip_suffix('"').expect("one string literal");
                ("string", Expression::Text(text.to_string()))
            }
            None if value.ends_with(['u', 'U']) => {
                ("unsigned int", Expression::Integer(value.to_string()))
            }
            None => ("int", Expression::Integer(value.to_string())),
        };
        let ty = ty.to_string();
        declare(name, Declared { ty, expression });
    }
    for at in words(&text, "enum") {
        let rest = &text[at + "enum".len()..];
        // An enum's body follows `enum`, an optional tag and an optional
        // `: type`; a declaration that names an enum ends first.
        let Some(open) = rest.find(['{', ';']) else {
            continue;
        };
        if rest.as_bytes()[open] != b'{' {
            continue;
        }
        let ty = match rest[..open].split_once(':') {
            Some((_, ty)) => ty.trim().to_string(),
            None => "int".to_string(),
        };
        let body = &rest[open + 1..];
        let body = &body[..body.find('}').expect("unterminated enum")];
        let mut items = vec![String::new()];
        let mut depth = 0;
        for character in body.chars() {
            match character {
                '(' => depth += 1,
                ')' => depth -= 1,
                ',' if depth == 0 => {
                    items.push(String::new());
                    continue;
                }
                _ => {}
            }
            items.last_mut().unwrap().push(character);
        }
        let mut previous = None;
        for item in items
            .iter()
            .map(|item| item.trim())
            .filter(|item| !item.is_empty())
        {
            let (name, expression) = match item.split_once('=') {
                Some((name, value)) => (name.trim(), Expression::Integer(value.trim().into())),
                None => (item, Expression::Next(previous)),
            };
            assert!(name.bytes().all(identifier), "unreadable enum case: {item}");
            let ty = ty.clone();
            declare(name, Declared { ty, expression });
            previous = Some(name.to_string());
        }
    }
    declared
}

/// Evaluates the header's integer constant expressions as C does for these
/// operators, in a wide integer so that no step overflows.
struct Evaluator<'a> {
    declared: &'a BTreeMap<String, Declared>,
    values: BTreeMap<String, i128>,
}
impl Evaluator<'_> {
    fn value(&mut self, name: &str) -> i128 {
        if let Some(&value) = self.values.get(name) {
            return value;
        }
        let declared = self.declared;
        let value = match &declared[name].expression {
            Expression::Text(_) => panic!("{name} is a string, not an integer"),
            Expression::Next(None) => 0,
            Expression::Next(Some(previous)) => self.value(previous) + 1,
            Expression::Integer(text) => {
                let tokens = tokens(text);
                let mut at = 0;
                let value = self.binary(&tokens, &mut at, 0);
                assert_eq!(at, tokens.len(), "unreadable value of {name}: {text}");
                value
            }
        };
        self.values.insert(name.to_string(), value);
        value
    }

    /// Operators bind as in C: multiplicative, then additive, then shifts,
    /// then &, ^ and |.
    fn binary(&mut self, tokens: &[String], at: &mut usize, level: usize) -> i128 {
        const LEVELS: [&[&str]; 6] = [
            &["|"],
            &["^"],
            &["&"],
            &["<<", ">>"],
            &["+", "-"],
            &["*", "/", "%"],
        ];
        if level == LEVELS.len() {
            return self.unary(tokens, at);
        }
        let mut left = self.binary(tokens, at, level + 1);
        while let Some(operator) = tokens
            .get(*at)
            .filter(|token| LEVELS[level].contains(&token.as_str()))
        {
            *at += 1;
            let right = self.binary(tokens, at, level + 1);
            left = match operator.as_str() {
                "|" => left | right,
                "^" => left ^ right,
                "&" => left & right,
                "<<" => left << right,
                ">>" => left >> right,
                "+" => left + right,
                "-" => left - right,
                "*" => left * right,
                "/" => left / right,
                _ => left % right,
            };
        }
        left
    }

    fn unary(&mut self, tokens: &[String], at: &mut usize) -> i128 {
        let token = tokens[*at].as_str();
        *at += 1;
        match token {
            "-" => -self.unary(tokens, at),
            "~" => !self.unary(tokens, at),
            "(" => {
                let value = self.binary(tokens, at, 0);
                assert_eq!(tokens[*at], ")");
                *at += 1;
                value
            }
            _ if token.as_bytes()[0].is_ascii_digit() => {
                let digits = token.trim_end_matches(['u', 'U', 'l', 'L']);
                match digits
                    .strip_prefix("0x")
                    .or_else(|| digits.strip_prefix("0X"))
                {
                    Some(hex) => i128::from_str_radix(hex, 16).unwrap(),
                    None => digits.parse().unwrap(),
                }
            }
            _ => self.value(token),
        }
    }
}

fn tokens(text: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let bytes = text.as_bytes();
    let mut at = 0;
    while at < bytes.len() {
        if bytes[at].is_ascii_whitespace() {
            at += 1;
            continue;
        }
        let length = if identifier(bytes[at]) {
            bytes[at..].iter().take_while(|&&b| identifier(b)).count()
        } else if text[at..].starts_with("<<") || text[at..].starts_with(">>") {
            2
        } else {
            1
        };
        tokens.push(text[at..at + length].to_string());
        at += length;
    }
    tokens
}

/// Each problem with the header's constants against Rust's.
fn problems(text: &str, rust: Vec<Constant>) -> Vec<String> {
    let declared = header(text);
    let mut evaluator = Evaluator {
        declared: &declared,
        values: BTreeMap::new(),
    };
    let mut problems = Vec::new();
    let mut rust_constants = BTreeMap::new();
    for (name, ty, value) in rust {
        if rust_constants.insert(name, (ty, value)).is_some() {
            problems.push(format!("{name} is declared twice in Rust"));
        }
    }
    for (name, constant) in &declared {
        let value = match &constant.expression {
            Expression::Text(text) => format!("{text:?}"),
            _ => {
                let value = evaluator.value(name);
                if !fits(&constant.ty, value) {
                    problems.push(format!("{name} = {value} does not fit {}", constant.ty));
                }
                value.to_string()
            }
        };
        let Some((rust_ty, rust_value)) = rust_constants.get(name.as_str()) else {
            problems.push(format!("{name} has no Rust constant"));
            continue;
        };
        let spelled: String = rust_ty.split_whitespace().collect();
        if rust_type(&constant.ty) != Some(spelled.as_str()) {
            problems.push(format!(
                "{name} is {} in the header and {rust_ty} in Rust",
                constant.ty
            ));
        }
        if *rust_value != value {
            problems.push(format!(
                "{name} is {value} in the header and {rust_value} in Rust"
            ));
        }
    }
    for name in rust_constants.keys() {
        if !declared.contains_key(*name) {
            problems.push(format!(
                "{name} is declared for Swift but not in the header"
            ));
        }
    }
    problems
}

#[test]
fn header_constants_are_the_rust_constants() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../Core/RotorFSCore.h");
    let problems = problems(&fs::read_to_string(path).unwrap(), rust());
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

/// The Darwin values the libc crate lacks, which Rust spells out, against the
/// SDK's headers, read as text.
#[test]
fn darwin_values_are_the_sdks() {
    let output = Command::new("/usr/bin/xcrun")
        .arg("--show-sdk-path")
        .output()
        .unwrap();
    assert!(output.status.success(), "xcrun found no SDK");
    let sdk = String::from_utf8(output.stdout).unwrap();
    let include = Path::new(sdk.trim()).join("usr/include");
    for (header, name, value) in [
        ("sys/syslimits.h", "NAME_MAX", crate::protocol::NAME_MAX),
        (
            "sys/fcntl.h",
            "F_FLUSH_DATA",
            crate::filesystem::F_FLUSH_DATA,
        ),
        (
            "netinet6/in6.h",
            "INET6_ADDRSTRLEN",
            crate::broker::INET6_ADDRSTRLEN,
        ),
        (
            "sys/posix_shm.h",
            "PSHMNAMLEN",
            crate::region::TLRegionNameBytes,
        ),
    ] {
        let text = fs::read_to_string(include.join(header)).unwrap();
        let defined: Vec<&str> = text
            .lines()
            .filter_map(|line| {
                let mut words = line.split_whitespace();
                (words.next() == Some("#define") && words.next() == Some(name))
                    .then(|| words.next())
                    .flatten()
            })
            .collect();
        assert_eq!(defined, [value.to_string()], "{name} in <{header}>");
    }
}

/// The reader itself: an enum without a fixed type is `int`, a case without
/// an initializer follows the one before it, initializers name earlier
/// constants and bind as in C, and comments, include guards and strings read
/// as C reads them. Each disagreement is reported.
#[test]
fn header_reader_reads_c() {
    let text = "#ifndef A_h\n#define A_h\n/* enum { Hidden = 1 }; */\n// enum { Gone };\n\
         typedef struct { char c[24]; } Record;\n\
         enum { First, Second = 1u << 3, Third, Fourth = (Second + 2) * 3 };\n\
         typedef enum : uint32_t { Wide = 0x80000000 } WideType;\n\
         enum { Size = 24 - Third % 5, Masked = ~0 & 0xff ^ 0x0f | 1 << 8 };\n\
         #define Key \"a // b\"\n#define Mask 0x10u\n#endif\n";
    let declared = header(text);
    let mut evaluator = Evaluator {
        declared: &declared,
        values: BTreeMap::new(),
    };
    let names: Vec<_> = declared.keys().map(String::as_str).collect();
    assert_eq!(
        names,
        [
            "First", "Fourth", "Key", "Mask", "Masked", "Second", "Size", "Third", "Wide"
        ]
    );
    for (name, ty, value) in [
        ("First", "int", 0),
        ("Second", "int", 8),
        ("Third", "int", 9),
        ("Fourth", "int", 30),
        ("Wide", "uint32_t", 0x8000_0000),
        ("Size", "int", 20),
        ("Masked", "int", 0x1f0),
        ("Mask", "unsigned int", 0x10),
    ] {
        assert_eq!(
            (declared[name].ty.as_str(), evaluator.value(name)),
            (ty, value)
        );
    }
    assert!(matches!(&declared["Key"].expression, Expression::Text(text) if text == "a // b"));
    let constant = |name: &'static str,
                    ty: &'static str,
                    value: &dyn std::fmt::Debug|
     -> Constant { (name, ty, format!("{value:?}")) };
    let rust = |second: i32, key: &str| {
        vec![
            constant("First", "c_int", &0),
            constant("Second", "c_int", &second),
            constant("Third", "u32", &9_u32),
            constant("Fourth", "c_int", &30),
            constant("Wide", "u32", &0x8000_0000_u32),
            constant("Size", "c_int", &20),
            constant("Masked", "c_int", &0x1f0),
            constant("Mask", "c_uint", &0x10_u32),
            constant("Key", "& str", &key),
            constant("Extra", "c_int", &1),
        ]
    };
    assert_eq!(
        problems(text, rust(8, "a // b")),
        [
            "Third is int in the header and u32 in Rust",
            "Extra is declared for Swift but not in the header",
        ]
    );
    assert_eq!(
        problems(text, rust(7, "a")),
        [
            "Key is \"a // b\" in the header and \"a\" in Rust",
            "Second is 8 in the header and 7 in Rust",
            "Third is int in the header and u32 in Rust",
            "Extra is declared for Swift but not in the header",
        ]
    );
    let wide = "enum { Wide = 0x80000000 };";
    assert_eq!(
        problems(wide, vec![constant("Wide", "c_int", &0)]),
        [
            "Wide = 2147483648 does not fit int",
            "Wide is 2147483648 in the header and 0 in Rust",
        ]
    );
    assert_eq!(
        problems(wide, Vec::new()),
        [
            "Wide = 2147483648 does not fit int",
            "Wide has no Rust constant"
        ]
    );
}
