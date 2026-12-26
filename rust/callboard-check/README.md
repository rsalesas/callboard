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
  an unsupported revision, and the listening request (`subscriptions/listen`): that it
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

## As a library

`callboard_check::check(&Options { … })` returns the same findings as a `Report`;
`Probes::read` and `Probes::parse` read a file of probes.
