# callboard-check

Starts a local MCP server over stdio, exactly as a host would, and reports check by
check whether it behaves as `docs/SPEC.html` says (§10). It works on any server, built
on the kit or not.

```
callboard-check [--json] [--strict] [--wait SECONDS] [--patience SECONDS] [--probes FILE] -- COMMAND [ARGUMENT…]
```

One line per check, and a non-zero exit if any failed. A breach of the protocol is a
failure; a departure from the kit's conventions alone is a warning, which fails the run
only with `--strict`.

## What it checks on its own

- **Sessions**: the opening exchange, every sessioned revision and an unknown one,
  `ping`, an unknown method, a notification, a line that is not JSON, a batch, a line
  far longer than a message, and exit once input closes.
- **Catalogue**: names, descriptions, schemas, hints, titles and a shared prefix.
- **Results**: an unknown tool and a call with no name are protocol errors.
- **Streams**: nothing but protocol on standard output.
- **The stateless revision** (`2026-07-28`): discovery, the caching hints, no `ping`,
  an unsupported revision, a request that does not say what its client can do, an
  `initialize` the revision has no use for, and the listening request (`subscriptions/listen`): that it
  is acknowledged, agrees to no more than was asked, and says nothing once cancelled.

On its own account it never calls a tool that exists.

## Product probes

Some promises only a product can exercise: that a tool declared read-only changes
nothing, that a path out of the root is refused, that a misspelt argument is turned
away. A product writes those calls down, with what each must answer, and ships the file
beside its server:

```json
{
  "probes": [
    {
      "name": "a parent path is refused",
      "params": { "name": "example_read", "arguments": { "file": "../outside.txt" } },
      "expect": { "result": { "isError": true, "structuredContent": { "code": "E_PATH_OUTSIDE_ROOT" } } }
    },
    {
      "name": "a call without a name is a protocol error",
      "params": { "arguments": {} },
      "expect": { "error": -32602 }
    }
  ],
  "slow": { "name": "example_wait", "arguments": { "seconds": 20 } }
}
```

```
callboard-check --probes probes.json -- ./example-server
```

### A probe

| Key | Meaning |
|---|---|
| `name` | What the finding is called: `probe.<name>`. No two alike. |
| `method` | The request's method. `tools/call` unless given. |
| `params` | The request's parameters, sent as written. An empty object unless given. |
| `expect` | What the reply must be. Required, and it must expect something. |

`expect` holds one or more of:

| Key | The reply must be |
|---|---|
| `error` | a protocol error with this code. Not together with the other two. |
| `result` | a result holding at least this. Every key written must be there with the value written, to any depth; keys not written are not looked at. An array or a plain value must match whole. |
| `text` | a result with a text block that contains this. |

A probe that fails says what differed, by path: `result.structuredContent.count:
expected 0, got 1`.

Probes run in the order written, in one session, after an opening exchange. A
**read-only probe** is therefore three probes: read the state, make the call that must
not change it, read the state again and expect the same. An **escape probe** is a call
with an absolute path, a parent path, or a link the product's own test set-up has made
to point out of the root, each expecting the refusal.

For every probe that calls a tool, the kit's conventions for a result are also looked
at, and reported together as `probes.envelopes`: the result says whether it is an error,
its text and its structured content agree, and a refusal carries a code and a sentence.

### A slow call

`slow` is the name and arguments of a tool call that takes long enough to be overtaken,
and is safe to start and abandon. With it two more things are checked:

- `probes.ping-during-call`: `ping` is answered while the call runs.
- `probes.cancelled-call`: once cancelled, the call is never answered, and the next
  request is.

### Mistakes in the file

A key the checker does not know is an error, as is a probe that expects nothing, a name
used twice, or `error` beside `result`. The file is read before any server is started,
so a probe cannot pass by being misspelt.

## Every check

The name is what a report line and `--json` carry. *Fails* is a breach of the protocol;
*warns* is a departure from the kit's conventions, which fails a run only with `--strict`.
Beside these, each probe in a product's file is a finding of its own, `probe.<name>`,
which fails when the reply is not what the probe expects.

| Check | When it is not met | What is checked |
|---|---|---|
| `initialize.answers` | fails | The opening exchange is answered with a result. |
| `initialize.revision` | fails | The revision asked for, when supported, is the one agreed. |
| `initialize.each-revision` | fails | Every sessioned revision is agreed when asked for, and an unknown one is not echoed back. |
| `initialize.server-info` | fails | The server gives its name and its version. |
| `initialize.capabilities` | fails | Capabilities are an object. |
| `initialize.instructions` | warns | The server gives instructions. |
| `ping` | fails | `ping` is answered with an empty result. |
| `unknown-method` | fails | An unknown method is refused with -32601. |
| `notification.unanswered` | fails | A notification is not answered. |
| `parse-error` | fails | A line that is not JSON is answered with -32700 and a null id. |
| `batch.refused` | warns | A batch is refused with -32600. |
| `large-line.survives` | fails | After a 4 MiB line that is not a message, the next request is answered. |
| `survives` | fails | After every check in the session, the server still answers `ping`. |
| `exits-on-close` | fails | The process exits once its input closes. |
| `stdout.only-json` | fails | Nothing but protocol lines appears on standard output. |
| `unprompted-requests` | warns | The server sends no request of its own. |
| `tools.listed` | fails | `tools/list` answers with a list. Skipped when the server declares no tools. |
| `tools.names` | fails | Every tool has a name of 1 to 64 letters, digits, `_` or `-`. |
| `tools.names-unique` | fails | No two tools share a name. |
| `tools.described` | fails | Every tool has a description. |
| `tools.input-schema` | fails | Every tool has an object schema for its input. |
| `tools.hints` | warns | Every tool states all four hints. |
| `tools.hints-consistent` | fails | No tool is both read-only and destructive. |
| `tools.titled` | warns | Every tool has a title. |
| `tools.prefix` | warns | The tool names share a prefix. |
| `tools.closed-schemas` | warns | Every input schema refuses undeclared arguments. |
| `tools.unknown-tool` | fails | A call to a tool that does not exist is refused with -32602. |
| `tools.nameless-call` | fails | A call with no name is refused with -32602. |
| `resources.listed` | fails | `resources/list` answers with a list when resources are declared. When they are not, it is refused with -32601, and anything else is a warning. |
| `prompts.listed` | fails | The same, for `prompts/list`. |
| `resources.unknown` | fails | Reading a resource that does not exist is an error. Made only of a server that declares resources. |
| `stateless.offered` | warns | Discovery lists the stateless revision. The rest of this group is not run when it does not. |
| `stateless.discover` | fails | `server/discover` answers with a complete result, capabilities, and how long it may be kept and for whom. |
| `stateless.server-info` | warns | Results name the server in their metadata. |
| `stateless.no-ping` | warns | `ping`, which the revision removed, is refused with -32601. |
| `stateless.tools-list` | fails | `tools/list` answers statelessly. |
| `stateless.caching-hints` | fails | A listing is marked complete and says how long it may be kept, and for whom. |
| `stateless.unsupported-revision` | fails | A revision the server does not speak is refused with -32022 and the supported list. |
| `stateless.no-initialize` | warns | An `initialize` that names the stateless revision is an error: the revision has no opening exchange, and leaves the code to the server. |
| `stateless.client-capabilities` | fails | A request without the client's capabilities in its metadata is refused with -32602. Every other stateless request the checker sends carries them. |
| `stateless.unknown-tool` | fails | A call to a tool that does not exist is refused with -32602. |
| `stateless.listen` | fails | A listening request is acknowledged first, under its own id. A warning when the server does not serve the request at all. |
| `stateless.listen-filter` | fails | The acknowledgement agrees to no more than was asked. |
| `stateless.listen-cancelled` | fails | Once cancelled, nothing more is said of the subscription, and the next request is answered. |
| `stateless.exits-on-close` | fails | The process exits once its input closes. |
| `probes.envelopes` | warns | Described under *Product probes*. |
| `probes.ping-during-call` | warns | Described under *A slow call*. |
| `probes.cancelled-call` | warns | Described under *A slow call*. Skipped when the server did not survive the ping check. |

## As a library

`callboard_check::check(&Options { … })` returns the same findings as a `Report`;
`Probes::read` and `Probes::parse` read a file of probes.
