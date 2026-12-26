use std::process::ExitCode;
use std::time::Duration;

use callboard_check::{Options, Probes, Verdict, check};

const USAGE: &str = "usage: callboard-check [--json] [--strict] [--wait SECONDS] [--patience SECONDS] [--probes FILE] -- COMMAND [ARGUMENT…]

Starts COMMAND as a local MCP server over stdio and checks what it answers.
No tool that exists is called unless a file of probes asks for it.

  --json       print the findings as JSON
  --strict     a warning fails the run too
  --wait       seconds to wait for any one answer (default 10)
  --patience   seconds the server has to exit once its input closes (default 5)
  --probes     a JSON file of the product's own calls and what each must answer

A file of probes looks like this:

  { \"probes\": [
      { \"name\": \"a parent path is refused\",
        \"params\": { \"name\": \"example_read\", \"arguments\": { \"file\": \"../x\" } },
        \"expect\": { \"result\": { \"isError\": true } } } ],
    \"slow\": { \"name\": \"example_wait\", \"arguments\": { \"seconds\": 20 } } }

Each probe is one request (tools/call unless \"method\" says otherwise) sent
with \"params\" as written, and \"expect\" says what the reply must be: \"error\"
(a protocol error with that code), \"result\" (a result holding at least the
keys written, to any depth) or \"text\" (a text block containing it). Probes
run in order in one session and each is reported as probe.NAME. \"slow\" names
a call long enough to be overtaken: with it, ping during a call and a
cancelled call are checked. See the crate's README for the rest.";

fn main() -> ExitCode {
    let mut arguments = std::env::args().skip(1);
    let (mut json, mut strict, mut wait, mut patience) = (false, false, 10.0, 5.0);
    let mut probes = None;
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
            "--probes" => arguments
                .next()
                .ok_or("--probes needs a file".to_owned())
                .and_then(|path| Probes::read(&path))
                .map(|read| probes = Some(read)),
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
        probes,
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
