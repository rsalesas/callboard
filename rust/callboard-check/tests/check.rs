use std::time::Duration;

use callboard_check::{Options, Probes, Report, Verdict, check};

fn run(mode: &str) -> Report {
    run_with(mode, None)
}

fn run_with(mode: &str, probes: Option<Probes>) -> Report {
    check(&Options {
        command: vec![
            env!("CARGO_BIN_EXE_fixture-server").to_owned(),
            mode.to_owned(),
        ],
        wait: Duration::from_secs(2),
        patience: Duration::from_millis(500),
        probes,
    })
    .expect("the fixture starts")
}

fn probes() -> Probes {
    Probes::read(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/probes.json")).expect("the probes")
}

fn detail<'a>(report: &'a Report, check: &str) -> &'a str {
    &report
        .findings
        .iter()
        .find(|finding| finding.check == check)
        .unwrap_or_else(|| panic!("no finding for {check}"))
        .detail
}

fn verdict(report: &Report, check: &str) -> Verdict {
    report
        .findings
        .iter()
        .find(|finding| finding.check == check)
        .unwrap_or_else(|| panic!("no finding for {check}"))
        .verdict
}

#[test]
fn a_server_built_on_the_kit_passes_with_nothing_to_warn_about() {
    let report = run("good");
    let trouble: Vec<_> = report
        .findings
        .iter()
        .filter(|f| matches!(f.verdict, Verdict::Fail | Verdict::Warn))
        .map(|f| format!("{}: {}", f.check, f.detail))
        .collect();
    assert!(trouble.is_empty(), "{trouble:#?}");
    assert!(report.passed());
    assert_eq!(verdict(&report, "initialize.each-revision"), Verdict::Pass);
    assert_eq!(verdict(&report, "large-line.survives"), Verdict::Pass);
    for check in [
        "stateless.no-initialize",
        "stateless.client-capabilities",
        "stateless.listen",
        "stateless.listen-filter",
        "stateless.listen-cancelled",
    ] {
        assert_eq!(verdict(&report, check), Verdict::Pass, "{check}");
    }
    assert!(
        report.count(Verdict::Pass) >= 30,
        "{} checks passed",
        report.count(Verdict::Pass)
    );
}

#[test]
fn each_way_of_getting_it_wrong_is_caught_and_named() {
    let report = run("bad");
    assert!(!report.passed());
    for check in [
        "initialize.revision",
        "initialize.server-info",
        "unknown-method",
        "notification.unanswered",
        "parse-error",
        "tools.names",
        "tools.described",
        "tools.input-schema",
        "tools.hints-consistent",
        "tools.unknown-tool",
        "tools.nameless-call",
        "exits-on-close",
        "stdout.only-json",
    ] {
        assert_eq!(verdict(&report, check), Verdict::Fail, "{check}");
    }
    for check in [
        "initialize.instructions",
        "batch.refused",
        "tools.hints",
        "tools.prefix",
        "stateless.offered",
    ] {
        assert_eq!(verdict(&report, check), Verdict::Warn, "{check}");
    }
}

#[test]
fn a_command_that_cannot_start_is_an_error_not_a_report() {
    let options = Options {
        command: vec!["/nonexistent/callboard-check-fixture".to_owned()],
        wait: Duration::from_secs(1),
        patience: Duration::from_secs(1),
        probes: None,
    };
    assert!(check(&options).is_err());
}

#[test]
fn a_listening_request_handled_wrongly_is_caught() {
    let report = run("mislistens");
    // It answers an opening exchange that names the stateless revision.
    assert_eq!(verdict(&report, "stateless.no-initialize"), Verdict::Warn);
    // It serves a request that does not say what its client can do.
    assert_eq!(
        verdict(&report, "stateless.client-capabilities"),
        Verdict::Fail
    );
    // It is acknowledged, under the right id…
    assert_eq!(verdict(&report, "stateless.listen"), Verdict::Pass);
    // …but agrees to a kind nobody asked for, and answers once cancelled.
    assert_eq!(verdict(&report, "stateless.listen-filter"), Verdict::Fail);
    assert_eq!(
        verdict(&report, "stateless.listen-cancelled"),
        Verdict::Fail
    );
}

#[test]
fn a_products_probes_are_run_and_each_is_a_finding() {
    let report = run_with("good", Some(probes()));
    let trouble: Vec<_> = report
        .findings
        .iter()
        .filter(|f| matches!(f.verdict, Verdict::Fail | Verdict::Warn))
        .map(|f| format!("{}: {}", f.check, f.detail))
        .collect();
    assert!(trouble.is_empty(), "{trouble:#?}");
    for check in [
        "probe.echo says it back",
        "probe.a misspelt argument is refused",
        "probe.an absolute path is refused",
        "probe.a parent path is refused",
        "probe.reading does not count",
        "probe.a call without a name is a protocol error",
        "probe.the tools are listed",
        "probes.envelopes",
        "probes.ping-during-call",
        "probes.cancelled-call",
    ] {
        assert_eq!(verdict(&report, check), Verdict::Pass, "{check}");
    }
    // Without a file of probes none of this is asked.
    assert!(
        run("good")
            .findings
            .iter()
            .all(|finding| !finding.check.starts_with("probe"))
    );
}

#[test]
fn a_promise_a_tool_does_not_keep_fails_its_probe_and_says_what_came_back() {
    // This server's read-only tool counts every time it is read.
    let report = run_with("lies", Some(probes()));
    assert!(!report.passed());
    assert_eq!(verdict(&report, "probe.nothing counted yet"), Verdict::Pass);
    assert_eq!(
        verdict(&report, "probe.reading does not count"),
        Verdict::Fail
    );
    let why = detail(&report, "probe.reading does not count");
    assert!(
        why.contains("result.structuredContent.count") && why.contains("expected 0"),
        "{why}"
    );
    // The rest of the file is still run.
    assert_eq!(
        verdict(&report, "probe.the tools are listed"),
        Verdict::Pass
    );
}

#[test]
fn a_reply_that_is_not_what_a_probe_expects_is_named_by_what_differs() {
    let probes = |expect: &str| {
        Probes::parse(&format!(
            r#"{{ "probes": [{{ "name": "p", "params": {{ "name": "example_echo", "arguments": {{ "text": "hello" }} }}, "expect": {expect} }}] }}"#
        ))
        .expect("the probes")
    };
    for (expect, said) in [
        (r#"{ "error": -32602 }"#, "expected the error -32602"),
        (r#"{ "text": "goodbye" }"#, "\"goodbye\""),
        (
            r#"{ "result": { "structuredContent": { "text": "goodbye" } } }"#,
            "result.structuredContent.text",
        ),
        (
            r#"{ "result": { "structuredContent": { "missing": 1 } } }"#,
            "result.structuredContent.missing",
        ),
    ] {
        let report = run_with("good", Some(probes(expect)));
        assert_eq!(verdict(&report, "probe.p"), Verdict::Fail, "{expect}");
        assert!(
            detail(&report, "probe.p").contains(said),
            "{expect}: {}",
            detail(&report, "probe.p")
        );
    }
}

#[test]
fn a_file_of_probes_that_cannot_mean_anything_is_refused_before_anything_starts() {
    for (file, said) in [
        ("not json", "not JSON"),
        (r#"{ "probe": [] }"#, "\"probe\""),
        (r#"{ "probes": [{ "name": "p", "params": {} }] }"#, "expect"),
        (
            r#"{ "probes": [{ "name": "p", "expect": {} }] }"#,
            "expects nothing",
        ),
        (
            r#"{ "probes": [{ "name": "p", "expects": { "error": 1 }, "expect": { "error": 1 } }] }"#,
            "\"expects\"",
        ),
        (
            r#"{ "probes": [{ "name": "p", "expect": { "error": 1 } }, { "name": "p", "expect": { "error": 1 } }] }"#,
            "twice",
        ),
        (
            r#"{ "probes": [{ "name": "p", "expect": { "error": 1, "result": {} } }] }"#,
            "both",
        ),
        (r#"{ "slow": { "arguments": {} } }"#, "name"),
    ] {
        let problem = Probes::parse(file)
            .err()
            .unwrap_or_else(|| panic!("{file}"));
        assert!(problem.contains(said), "{file}: {problem}");
    }
    assert!(Probes::read("/nonexistent/probes.json").is_err());
}
