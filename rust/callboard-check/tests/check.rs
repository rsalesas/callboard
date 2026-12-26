use std::time::Duration;

use callboard_check::{Options, Report, Verdict, check};

fn run(mode: &str) -> Report {
    check(&Options {
        command: vec![
            env!("CARGO_BIN_EXE_fixture-server").to_owned(),
            mode.to_owned(),
        ],
        wait: Duration::from_secs(2),
        patience: Duration::from_millis(500),
    })
    .expect("the fixture starts")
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
    };
    assert!(check(&options).is_err());
}

#[test]
fn a_listening_request_handled_wrongly_is_caught() {
    let report = run("mislistens");
    // It is acknowledged, under the right id…
    assert_eq!(verdict(&report, "stateless.listen"), Verdict::Pass);
    // …but agrees to a kind nobody asked for, and answers once cancelled.
    assert_eq!(verdict(&report, "stateless.listen-filter"), Verdict::Fail);
    assert_eq!(
        verdict(&report, "stateless.listen-cancelled"),
        Verdict::Fail
    );
}
