# Instructions for coding agents

## Build and test

Follow [Test](docs/DEVELOPMENT.md#test) in the development guide, and run `./script/test.sh`, the complete test suite, before you commit. The [development guide](docs/DEVELOPMENT.md) also covers the requirements, signing, building, installing a build and repairing its registration.

A commit that changes only Markdown files or images, such as `README.md`, the guides in `docs/` or `docs/images/`, needs no full run: check that its relative links and anchors resolve instead. A commit that changes only the website in `site/` needs no full run either: run `python3 site/build.py && python3 site/check.py`, as [site/README.md](site/README.md) describes, and do the same when you change the images in `docs/images/` that the site uses or checks. Two files are exceptions:

- `docs/DESIGN.md`: `script/generate_report_codes.py` generates the report catalog from its "Report codes" table. Run `python3 script/generate_report_codes.py --check`, and run the full suite if the table changes.
- `CHANGELOG.md`: it feeds the release notes. Run `python3 -m unittest script/release/test_release.py`.

A commit that changes only comments in Swift files needs no full run either: check that the diff changes no code and that `git diff --check` passes. Some tests read a source file as text and look for its code in order, so search `Tests/` for each changed file's path, for example `git grep -n 'Service/RotorFSServiceProtocol.swift' Tests`. If a test reads the part of the file where the comment changed, run the full suite. This does not cover Rust: its doc comments run as tests and Clippy checks them.

## Configuration format

A change to the configuration format must ship a migration from the last released schema. The frozen schema-7 configuration in `Tests/TLProductCoreTests.swift` enforces this, and **Reset RotorFS…** covers only a configuration that can't be read. See [Configuration format changes](docs/DEVELOPMENT.md#configuration-format-changes).

## Commit subjects and pull request titles

Pull requests merge with a merge commit, so every commit subject in a pull request lands on `main`. Commit subjects and pull request titles use one format:

```text
<scope>: <summary>
```

- **Scope:** one lowercase word, hyphenated if needed, that names the area of the change. Use one of the project's scopes, for example `agent`, `app`, `build`, `ci`, `connection`, `core`, `docs`, `fskit`, `install`, `network`, `peer-control`, `perf`, `settings`, `test`, `transport` or `ui`. Use `perf` for performance work, not `performance`.
- **Summary:** what the change does, in plain words. Start with a lowercase verb in the imperative mood, such as "keep", "remove" or "start". Write one line, with no trailing period and no issue number.
- Give every commit its own scoped subject, including a fix made during review. Do not use `fix:`, `wip` or a subject without a scope.
- Do not name a coding agent or tool in a subject or title, as a prefix or anywhere else.

Examples:

```text
docs: explain how to install a release
core: reject a read past the end of a file
ui: keep the pairing code on one line
```

## Pull request bodies

- Say what changed and why, then how you validated it.
- Write `Fixes #N` when the pull request resolves an issue, and `Refs #N` when it only contributes to one.
- Write the body to a file and pass it with `gh pr create --body-file <file>`. Do not pass it through a shell heredoc: an unquoted heredoc runs anything in backticks or `$(…)`.
