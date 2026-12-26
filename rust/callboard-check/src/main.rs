use std::process::ExitCode;
use std::time::Duration;

use callboard_check::{Options, Verdict, check};

const USAGE: &str = "usage: callboard-check [--json] [--strict] [--wait SECONDS] [--patience SECONDS] -- COMMAND [ARGUMENT…]

Starts COMMAND as a local MCP server over stdio and checks what it answers.
No tool that exists is ever called.

  --json       print the findings as JSON
  --strict     a warning fails the run too
  --wait       seconds to wait for any one answer (default 10)
  --patience   seconds the server has to exit once its input closes (default 5)";

fn main() -> ExitCode {
    let mut arguments = std::env::args().skip(1);
    let (mut json, mut strict, mut wait, mut patience) = (false, false, 10.0, 5.0);
    let mut command = Vec::new();
    while let Some(argument) = arguments.next() {
        let mut seconds = |name: &str| {
            arguments
                .next()
                .and_then(|v| v.parse::<f64>().ok())
                .filter(|v| *v > 0.0)
                .ok_or(format!("{name} needs a number of seconds"))
        };
        let parsed = match argument.as_str() {
            "--json" => {
                json = true;
                Ok(())
            }
            "--strict" => {
                strict = true;
                Ok(())
            }
            "--wait" => seconds("--wait").map(|v| wait = v),
            "--patience" => seconds("--patience").map(|v| patience = v),
            "--" => {
                command = arguments.by_ref().collect();
                Ok(())
            }
            "-h" | "--help" => {
                println!("{USAGE}");
                return ExitCode::SUCCESS;
            }
            other => Err(format!("unknown option {other}")),
        };
        if let Err(problem) = parsed {
            eprintln!("{problem}\n\n{USAGE}");
            return ExitCode::from(2);
        }
    }
    if command.is_empty() {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    }

    let options = Options {
        command,
        wait: Duration::from_secs_f64(wait),
        patience: Duration::from_secs_f64(patience),
    };
    let report = match check(&options) {
        Ok(report) => report,
        Err(problem) => {
            eprintln!("{problem}");
            return ExitCode::from(2);
        }
    };
    if json {
        println!("{:#}", report.to_json());
    } else {
        for finding in &report.findings {
            let mark = match finding.verdict {
                Verdict::Pass => "pass",
                Verdict::Warn => "WARN",
                Verdict::Fail => "FAIL",
                Verdict::Skip => "skip",
            };
            if finding.detail.is_empty() {
                println!("{mark}  {}", finding.check);
            } else {
                println!("{mark}  {}: {}", finding.check, finding.detail);
            }
        }
        println!(
            "\n{} passed, {} warnings, {} failed",
            report.count(Verdict::Pass),
            report.count(Verdict::Warn),
            report.count(Verdict::Fail)
        );
    }
    let failed = !report.passed() || (strict && report.count(Verdict::Warn) > 0);
    if failed {
        ExitCode::FAILURE
    } else {
        ExitCode::SUCCESS
    }
}
