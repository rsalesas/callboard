//! The guide lists every check by name, and names no check that is not made.

use std::collections::BTreeSet;

/// The names given to `expect`, `prefer` and `add` in the source: the first
/// argument, when it is a literal.
fn made() -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    for source in [
        include_str!("../src/lib.rs"),
        include_str!("../src/probes.rs"),
    ] {
        for call in [".expect(", ".prefer(", ".add("] {
            for (at, _) in source.match_indices(call) {
                let rest = source[at + call.len()..].trim_start();
                let Some(rest) = rest.strip_prefix('"') else {
                    continue;
                };
                let Some(end) = rest.find('"') else { continue };
                let name = &rest[..end];
                let looks_like_one = !name.is_empty()
                    && name
                        .chars()
                        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || "-.".contains(c));
                if looks_like_one {
                    names.insert(name.to_owned());
                }
            }
        }
    }
    names
}

/// The names in the first column of the guide's table of checks.
fn documented() -> BTreeSet<String> {
    let guide = include_str!("../README.md");
    let table = guide
        .split("## Every check")
        .nth(1)
        .expect("the guide has a table of checks");
    table
        .lines()
        .take_while(|line| !line.starts_with("## "))
        .filter_map(|line| line.strip_prefix("| `"))
        .filter_map(|line| line.split('`').next())
        .map(str::to_owned)
        .collect()
}

#[test]
fn the_guide_lists_the_checks_the_code_makes_and_no_other() {
    let (made, documented) = (made(), documented());
    assert!(made.len() > 40, "the scan found only {}", made.len());
    let unlisted: Vec<_> = made.difference(&documented).collect();
    assert!(
        unlisted.is_empty(),
        "made but not in README.md: {unlisted:?}"
    );
    // Two checks are named through a variable, which the scan cannot see.
    let unmade: Vec<_> = documented
        .difference(&made)
        .filter(|name| !["resources.listed", "prompts.listed"].contains(&name.as_str()))
        .collect();
    assert!(unmade.is_empty(), "in README.md but not made: {unmade:?}");
}

/// The other way of finding them out: every finding of real runs, whatever
/// way its name was made, is one the guide lists.
#[test]
fn every_finding_of_a_run_is_a_check_the_guide_lists() {
    let documented = documented();
    for mode in ["good", "bad", "mislistens"] {
        let report = callboard_check::check(&callboard_check::Options {
            command: vec![
                env!("CARGO_BIN_EXE_fixture-server").to_owned(),
                mode.to_owned(),
            ],
            wait: std::time::Duration::from_secs(2),
            patience: std::time::Duration::from_millis(500),
            probes: None,
        })
        .expect("the fixture starts");
        assert!(report.findings.len() > 20, "{mode}");
        for finding in &report.findings {
            assert!(
                documented.contains(&finding.check),
                "{mode}: {} is not in README.md",
                finding.check
            );
        }
    }
}
