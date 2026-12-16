# HANDBOOK_GAPS.md — Handbook v2.2 vs. reality on `depot`

**Audit scope:** every gap discovered while building `depot` (Local + Mount + Object unified
object storage gateway) across 7 seeds and 5 stages, on **Hale 0.41** with **Handbook v2.2**.

**Method:** each entry below is (a) what the Handbook says or omits, (b) what the compiler
actually did, (c) the minimal working shape, and (d) a concrete v3 proposal. Entries marked
**[verified]** were reproduced firsthand during QA (with the exact command or probe); entries
marked **[reported]** come from the implementing stage's notes and were confirmed to be
consistent with the shipped code and passing gates.

Handbook nodes consulted: `HANDBOOK.md`, `topics/{architecture-and-laws, collections-and-state,
data-and-codecs, errors-and-control, http-and-api, loci-and-packages, strings-and-json,
testing-and-tools}.md`, `recipes/{tower, fleet, crud, rest_api}`.
Stdlib oracle: `Toolchain::doc` only (no brute-force probing, no dotfiles).

---

## 0. Executive summary — the five gaps that cost the most time

| # | Gap | Class | Cost |
|---|---|---|---|
| **G1** | The `reveal_text()` rule is stated as "same statement as the wire write"; the real rule is a **taint rule** — no retaining sink (`std::hex::encode`) may appear anywhere in the chain | wrong rule, not missing detail | blocked `S3Backend` entirely until a hand-rolled hex encoder was written |
| **G2** | **`api` route params must name fields of the request record** — a locked route string can silently be unimplementable | missing compiler law | hard error on the spec's own `list_objects` route |
| **G3** | **Cross-binary bus start order**: a publisher's birth hard-fails if the unix socket does not exist yet | missing operational law | gateway would not boot; whole live E2E blocked |
| **G4** | **No directory removal anywhere** (`rmdir` absent; `unlink` refuses dirs; `std::process::run` denied under `hale test`) | missing capability + missing workaround | every test suite leaks an empty temp tree forever |
| **G5** | **No documented way to feed runtime config into a `main locus`** — params are literals, and `fn main()` construction syntax is undocumented for `main locus` | missing recipe | live E2E could not select temp roots without inventing the shape |

---

## 1. Secrets & the `reveal_text()` taint rule — **G1** [verified]

**Handbook (`architecture-and-laws.md` §3, `HANDBOOK.md` gotcha 6):**
> "`reveal_text()` single-statement wire rule: Consume in the *same statement* inside outbound
> HTTP `headers`/`body` or `matches(...)` — never bind to `let`, log, or return."

**Reality.** Obeying that literally still fails. `std::hex::encode(...)` is classified by the
checker as a **retaining text sink**, so even *inside* the one wire statement this is rejected:

```hale
// REJECTED — hex::encode is a retaining sink on the revealed path
headers: "x-amz-date: " + amz + "\nauthorization: AWS4-HMAC-SHA256 Credential=" + ak
       + ", SignedHeaders=..., Signature=" + std::hex::encode(sig),
```

The accepted shape (shipped in `backends/backends.hl`, lines ~440–600) inlines the **whole
four-step HMAC key chain** in the `headers:` expression and renders the digest with a
hand-rolled encoder built only from arithmetic + the builtin slice operator:

```hale
fn hex_lower(b: Bytes) -> String {           // backends/backends.hl:360
    let table = "0123456789abcdef";
    let mut out = "";
    for i in 0..len(b) {
        let v = b.byte_at(i);                // (via bytes_view)
        out += table[(v >> 4)..(v >> 4) + 1];
        out += table[(v & 15)..(v & 15) + 1];
    }
    return out;
}
```

Also undocumented: a `@secret` **fn parameter** may not be `let`-bound, returned, or passed to
a non-pure call, so **a standalone "sign with the secret" helper is impossible** — the chain
must be inline in the statement. The pure, testable seam (`sigv4_auth_header`) must take the
secret as a *plain* `String` and use `std::hex::encode` there (no reveal ⇒ no taint).

**The stdlib oracle states the rule correctly** — `Toolchain::doc { topic: "std::secret" }` says
the revealed value "reaches a wire write's payload, a comparison of the whole value or a
`@secret` parameter in the same statement, and is never bound, stored, returned, used to decide
a branch or handed to `std::process`."

**v3 proposal.** Replace the "single-statement wire rule" bullet with the taint rule *and* the
sink classification list (which stdlib calls are pure vs. retaining). Add a worked SigV4 example
showing `hex_lower` — SigV4 is the canonical case and every team will hit it. Cross-link
`Toolchain::doc { topic: "std::secret" }` as the authoritative source.

---

## 2. `api` route params must be fields of the request record — **G2** [verified]

**Handbook (`http-and-api.md` §Option A):** says `http::Rest` "automatically fills request struct
fields from `{path}` params, `?query` params, and JSON body fields" — silent on the constraint.

**Reality.** The compiler enforces:

```text
error: the parameter {name} names no field of its request
```

So a **locked route string** can be unimplementable by the natural request type. `depot`'s spec
locks `GET /api/buckets/{name}/objects`, but the natural request for a list is
`ObjectKeyReq { bucket, key }` — which has no `name` field. Working fix (shipped):

```hale
// keep the route string LOCKED; adapt the request record instead
fn list_objects(req: proto::BucketKey) -> proto::ObjectList {     // BucketKey HAS `name`
    return self.catalog.list_objects(proto::ObjectKeyReq { bucket: req.name, key: "" });
}
```

**v3 proposal.** State the law explicitly in `http-and-api.md`: *every `{param}` in an `api` row
must be a field name on that row's request record; the record type, not the route, is what you
adapt.* Add the "locked spec route" workaround as a two-line pattern.

---

## 3. Cross-binary bus start order (unix binding) — **G3** [verified]

**Handbook (`architecture-and-laws.md` §4):** only says transport bindings must *match*
(`unix("...")` in both publisher and subscriber) — nothing about **ordering**.

**Reality.** Booting the publisher before the subscriber **hard-fails the publisher's birth**:

```text
Hale structural failure: bus binding for subject depot.object.changed
(unix:///tmp/depot-events.sock) could not be realized — a declared binding the broker
cannot honor fails the declaring locus's birth
```

The **subscriber** creates the socket. So the only working order is:

```sh
rm -f /tmp/depot-events.sock          # stale socket also blocks
./node/node &                         # SUBSCRIBER first — creates the socket
# wait until [ -S /tmp/depot-events.sock ]
./gateway/gateway &                   # publisher second
```

This is now the first thing `smoke_e2e.sh` does (§ boot), with a bounded wait loop and a clear
failure message pointing at the log.

**v3 proposal.** Add a **"Multi-binary boot order"** section: *subscribers create unix bus
sockets; start every subscriber before any publisher; delete a stale socket first.* Include the
exact failure string so agents can recognize it, and the 100 × 0.1s `[ -S ]` wait idiom.

---

## 4. No directory removal — **G4** [verified]

**Handbook (`testing-and-tools.md` §3):** recommends cleanup in a guard locus's `dissolve()`
with `std::io::fs::unlink(self.path)`.

**Reality.** That only works for files:

| Attempt | Result |
|---|---|
| `std::io::fs::unlink(dir)` | `IoError kind=permission_denied` (EPERM) — refuses directories |
| `std::io::fs::rmdir` | **does not exist** (`Toolchain::doc { topic: "std::io::fs" }` → 14 entries, no rmdir) |
| `std::process::run("/bin/rm ...")` inside `hale test` | `IoError kind=not_found` — subprocess execution is **denied in test mode** |

So a test can recursively purge payload **files** but can never remove the empty tree. Every
suite in `depot` leaves `/tmp/depot-{backends,catalog,router}-test-<pid>` behind. QA had to
sweep ~30 of them by hand after the run.

**v3 proposal.** Either (a) add `std::io::fs::rmdir(path)` / `remove_dir_all(path)` to the stdlib,
or (b) document the workaround explicitly: *tests purge files in `dissolve()`; the enclosing
harness (or QA) must sweep the empty roots; never shell out to `rm` from a test.* Until then add
"empty directory trees leak from tests" to the testing node as a known cost.

---

## 5. Runtime configuration of a `main locus` — **G5** [verified]

**Handbook:** `loci-and-packages.md` documents `fn main() { App { }; }` and `crud/main.hl` shows
`std::env::var("PORT")` inside a **single-seed `std::http::Server`** main. Nowhere is it shown
how to feed environment values into a `main locus`'s **params**.

**Reality.** The working shape (now in `gateway/main.hl`, verified 0 findings) is to construct
the `main locus` in `fn main()` with an explicit child-locus literal:

```hale
fn main() {
    let mut local_root = std::env::var("DEPOT_LOCAL_ROOT");
    if len(local_root) == 0 { local_root = "/tmp/depot-local"; }
    let mount_dir = std::env::var("DEPOT_MOUNT_DIR");
    DepotGateway {
        router: router::StorageRouter {
            local: backends::LocalBackend { root_dir: local_root },
            mount: backends::MountBackend { mount_dir: mount_dir },
        },
    };
}
```

Notes the Handbook does not give: partial-construction of a `main locus` (naming one param,
letting the rest default) works; `std::env::var` returns `""` for unset, so the empty-check is
the idiom; and this is the *only* place a nested locus literal may appear in a `main locus`
construction.

**v3 proposal.** Add a **"Configured `main locus`"** recipe: env → param plumbing, partial
construction, empty-string-as-unset, plus a warning that a hard-coded param literal is otherwise
the only option (there is no config file hook).

---

## 6. Other verified gaps (smaller, still costly)

### 6.1 `@form(lru_cache)` has no `.entries` — **iteration asymmetry**
`collections-and-state.md`'s table lists iteration for `hashmap` (`.entries`) and `vec` (`.items`)
and correctly shows `—` for `lru_cache`, but does not warn what that *means*. Reality: a cache
cannot be swept by prefix/bucket; invalidation must be per-exact-key. In `depot` this forced
`delete_bucket` to rely on the "bucket must be empty" law for correctness. **v3:** add an explicit
"no iteration ⇒ no bulk invalidation" warning with the per-key workaround.

### 6.2 `@form(lru_cache)` `indexed_by` needs a String/Int field on the *stored record*
Storing the request type directly is impossible when it lacks the key field; you must wrap it
(`type SeenPut { idempotency_key: String; object_id: String; }`). The Handbook says keys must be
"an `Int` (or `distinct Int`) or `String` field on the record" but gives no example of the
wrapper. **v3:** one wrapper snippet.

### 6.3 `@bounded_by` is required on *bus subscriber handlers*, not just request handlers
`HANDBOOK.md` gotcha 7 and `loci-and-packages.md` §4 frame `@bounded_by` as being for "domain-capped
hashmap inserts or raw HTTP handlers". Reality: a `bus { subscribe ... }` handler that pushes into
a bounded `@form(heap)`/`ring_buffer` also trips the unbounded-allocation advisory and needs
`@bounded_by(queue)`. **v3:** widen the advisory examples to include bus subscribers and long-lived
`run()` loops.

### 6.4 `or { ... }` needs a trailing semicolon — and fails *far away* from the cause
`errors-and-control.md` shows `parse(s) or { return error_resp(400, err.kind); }` (no trailing `;`),
which is valid **only** when the block diverges via `return`. When the block's last statement is a
`fail`, omitting the `;` produces `parse error: expected ;, got Return` **plus** cascading
`expected top-level declaration, got RBrace` errors dozens of lines below. **v3:** state that the
`or { }` statement needs its own `;`, and that RBrace cascades usually mean "look up ~40 lines for
an `or { }` missing its semicolon."

### 6.5 Value-position `or` fallbacks must match the *success* type
`errors-and-control.md` says "Same type as success" — correct but easy to miss when the fallback
looks like an error value. `let v = f() or proto::DepotError::Internal(..)` is a type error when
`f()` returns `String`. To *capture* an error variant in a test, the working idiom is a block that
diverges:

```hale
let v = call() or { return error_kind(err); };   // fn returns String
```

**v3:** add the "capture the variant" recipe, since every test suite needs it.

### 6.6 `() fallible(E)` calls can never be bound — even to *test* them
`errors-and-control.md` warns against `let _ = ...`. Consequence for tests: you cannot assert on a
unit-returning fallible call directly; you must use the statement form with an `or { }` block that
records the tag:

```hale
call() or { tag = error_tag(err); };             // statement, no binding
```

**v3:** note the testing consequence explicitly.

### 6.7 `std::regex` is unusable for validation
Not mentioned anywhere; agents will reach for it (it is in the module list). Reality: `matches` is
an **exact full-string match**, and `find` returned `-1` even for plain literals in probing.
Validation must be `cp_at` / `bytes_view` / `split` loops. **v3:** mark `std::regex` as
"not for validation; see the byte-loop pattern" in `strings-and-json.md`.

### 6.8 No `\u{...}` / `\xNN` escapes; `String` is NUL-terminated
`strings-and-json.md` lists `\"` and raw strings but never says which escapes do **not** exist.
`\u{...}`/`\xNN` are **lex errors**; `\\` and `\"` are fine. And a NUL byte truncates a `String`
(so "reject NUL in keys" is unspellable — no runtime check needed, but also no way to *test* it).
**v3:** an explicit escape table, plus the NUL-termination note (it silently changes `len`).

### 6.9 `fallible(A | B)` union syntax is rejected in `fn` signatures
`errors-and-control.md` §1 shows `type LoadErr = IoError | ParseError;` and `or raise` auto-wrap,
which invites `fn f() -> T fallible(IoError | ParseError)`. Reality: `parse error: expected ), got
Pipe`. Pick one error type (depot uses a single `DepotError` for every Layer-1 method). **v3:**
clarify that union errors are *types*, not signature syntax; the signature takes one named error.

### 6.10 `std::hex::decode` returns `Bytes`, not an enum
Testing hex-ness reads naturally as `match std::hex::decode(s) { .Ok(_) -> ... }` — a type error,
because the success type is `Bytes`. **v3:** add to the codec table: `std::hex::decode(String) ->
Bytes fallible(ParseError)`.

### 6.11 Multi-line `fn` signatures with a trailing comma before `)` parse-fail
`parse error: expected parameter name, got RParen`. The Handbook's style guide encourages
multi-line parameter lists but never says the trailing comma is illegal. **v3:** state it, or fix
the parser (a trailing comma is legal in nearly every other language).

### 6.12 `std::bytes::from_int(n)` yields ONE byte
`std::bytes` is listed in the doc oracle but this semantic trap isn't in the Handbook: `from_int`
produces a single byte (low 8 bits), not a codepoint/UTF-8 encoding. Anyone building bytes from
numbers gets silent truncation. **v3:** one line in `strings-and-json.md` §4.

### 6.13 Test-file imports of a **sibling** seed need `../../proto`
`HANDBOOK.md` gotcha 5 says tests import the parent via `import ".." as core;` — true for a
`tests/` dir inside the seed. But a test that needs a *sibling* seed (e.g. `catalog/tests/…`
needing `proto/`) must write `import "../../proto" as proto;`: `"../proto"` resolves to
`catalog/proto` (which does not exist), not to the repo-root `proto/`. **v3:** add the sibling
variant with a diagram.

### 6.14 `Time` has no method chaining, and `Time` in JSON is RFC 3339 with sub-second precision
Covered for `iso8601`, but two adjacent surprises: `created_at` comes back as
`"2026-12-13T22:58:16.747946Z"` (microseconds, not whole seconds), and any assertion written
against a whole-second timestamp silently fails. **v3:** show a real serialized `Time` value.

### 6.15 `std::http::Rest` error bodies are not the spec's shape
`http-and-api.md` warns about `{"refusal": ...}`, but does not enumerate what an agent actually
sees. Verified live from `depot`: tagged enum variants serialize as `{"NotFound":"object not
found"}`, `{"Conflict":"duplicate idempotency key"}`, `{"QuotaExceeded":"bucket quota exceeded"}`,
`{"BackendDown":"nas mount unavailable"}`, `{"Invalid":"invalid object key"}`, with statuses
**404 / 409 / 422 / 422 / 422**. `422` (not `400`) is the auto-mapping for untagged variants —
worth knowing before writing assertions. **v3:** a status-mapping table (`@not_found`→404,
`@conflict`→409, everything else→422) with the actual serialized body shape.

---

## 7. Operational / process gaps (not language, still Handbook v3 material)

### 7.1 `hale test` sandbox denies subprocesses — plan cleanup accordingly
`std::process::run` fails with `IoError kind=not_found` even for `/bin/rm` **inside `hale test`**.
Combined with G4, this means test cleanup is *files-only, always*. **v3:** a "test sandbox
capabilities" table (fs: read/write/unlink files; no dir removal; no subprocess; no network).

### 7.2 No observability seam for a bus-only binary
A bus-only subscriber binary with just `run() { while !self.draining { sleep(100ms); } }` and **no
HTTP surface** leaves no way to ask it how many events it consumed. (The storage node now exposes
`/node/stats` on its `std::http::Server`, so the smoke test CAN assert lateral delivery —
`put_events` / `delete_events` / `total_events`.) **v3:** document the idiom for making a worker
inspectable (a tiny `std::http::Server` on a side port, or a `unix::Rpc` surface), since "prove the
message arrived" is a routine QA need.

### 7.3 The ops/guard layer rejects legitimate temp-file scripts
Writing a probe that does `rm -rf /tmp/...` or `rm -f <sentinel>` was refused by the shell
position (twice), while `mktemp -d` + `mv` was accepted. The workaround for the "unmount the NAS"
test is to **rename** the sentinel away rather than delete it — which is a *better* test anyway
(it exercises the same `file_exists` law and leaves the fixture recoverable). **v3:** a
"destructive shell hygiene" note: prefer `mktemp -d`, `mv`, and explicit narrow `rm -f` of your own
files; avoid blanket `rm -rf`.

### 7.4 Heredocs and multi-line shell commands are unreliable through the ops position
Three separate probe attempts came back **empty with exit 0** — the heredoc body was swallowed.
The reliable shapes are (a) write a real `.sh` file with the file hand, then `sh file.sh`; or (b)
a single-line command. **v3:** tell agents to write scripts as files rather than heredocs.

---

## 8. What the Handbook got **right** (worth keeping in v3)

Not everything was friction. These saved real time and should survive the rewrite:

- **The `core/` + `app/` split rationale** (`architecture-and-laws.md` §1): the reason *why* tests
  cannot certify `claims` on instances born outside `main locus` is stated precisely and is
  correct. It directly shaped `depot`'s Layer 1 / Layer 2 split.
- **`placement` all-or-nothing `where async_io`** (`architecture-and-laws.md` §3): the rule that a
  blocking `std::io::fs` locus must ride a plain `cooperative(pool = work)` pool is correct and
  `hale verify` enforces it. `depot`'s router rides `work`, `web`/`front` ride `edge where async_io`.
- **`api` + `http::Rest` with `fallback:` on the same port** worked exactly as documented: one
  port (8095) served the 10 RPC routes *and* the static `/healthz`, `/`, and 404 fallback.
- **`@wire_case(snake)` auto `parse`/`name`** eliminated every string if-ladder, exactly as promised.
- **`x?: T` + `api_decode`** handled sparse `PATCH /api/buckets/{name}` correctly with no
  hand-written `has_*` fields.
- **`closure` + `on_failure`**: `closure quota_conserved { self.total_used ~~ self.bytes_added -
  self.bytes_removed within 0; epoch tick; }` accepted an **arithmetic expression** on the right of
  `~~` (undocumented but works), and `on_failure(c, err) { restart(c) for 3; }` compiled cleanly.
- **`Toolchain::doc` as the oracle** was decisive: the `std::secret` entry states the reveal rule
  correctly (G1), and `std::io::fs`'s 14-entry list is what *proved* `rmdir` does not exist (G4).
  Every claim in this document was checked against it rather than guessed.
- **`fleet locus` + `hale fleet check`**: the derived route printed exactly as specified
  (`gw-0 -> rep-0, rep-1`, 3 instances, 1 route) with cross-binary claims, on the first try.
- **`@sealed` + `forbid reaches(...) avoiding ...` + `effects(secret_use)`**: all six gateway
  claims verified with **0 findings**, including proving the edge never bypasses the router.

---

## 9. Prioritized v3 backlog

| Priority | Item | Gap |
|---|---|---|
| **P0** | Rewrite the `reveal_text` section as a taint rule + sink list + worked SigV4 example | G1 |
| **P0** | Document `api` route-param ⇄ request-field law + the locked-route workaround | G2 |
| **P0** | New "Multi-binary boot order" section (subscriber first; stale socket; wait loop) | G3 |
| **P0** | Fix or document directory removal (`rmdir`/`remove_dir_all`) + test-sandbox capability table | G4, 7.1 |
| **P1** | "Configured `main locus`" recipe (env → params, partial construction) | G5 |
| **P1** | Status-mapping table for `http::Rest` errors (404/409/422 + body shape) | 6.15 |
| **P1** | `@bounded_by` examples widened to bus subscribers and `run()` loops | 6.3 |
| **P1** | `or { }` trailing-semicolon law + RBrace-cascade diagnosis | 6.4, 6.5, 6.6 |
| **P2** | `@form(lru_cache)` no-iteration / wrapper-record / bulk-invalidation warnings | 6.1, 6.2 |
| **P2** | Escape table (`\u`, `\x` illegal) + NUL-termination semantics | 6.8 |
| **P2** | `std::regex` "not for validation"; `hex::decode`→`Bytes`; `bytes::from_int` one-byte | 6.7, 6.10, 6.12 |
| **P2** | Sibling-seed test import path (`../../proto`) | 6.13 |
| **P2** | Worker observability idiom (inspect a bus-only binary) | 7.2 |
| **P3** | Union-error signature clarification; trailing-comma parse rule | 6.9, 6.11 |
| **P3** | Agent shell hygiene (scripts as files, `mktemp`+`mv`, no blanket `rm -rf`) | 7.3, 7.4 |

---

## 10. Reproduction commands

Every **[verified]** claim above is reproducible with the committed tree:

```sh
# G1 — the taint rule (the working encoder + inline chain)
Toolchain::doc { topic: "std::secret" }              # authoritative reveal rule
# see backends/backends.hl: hex_lower (:360), reveal_text (:460, :520, :583)

# G2 — route param law
Toolchain::check { target: "./router" }              # passes with BucketKey adapter

# G3 — boot order (the smoke script's §1 boot block)
sh smoke_e2e.sh                                      # 79 checks, boots rep -> gw

# G4 — no directory removal
Toolchain::doc { topic: "std::io::fs" }              # 14 entries; no rmdir
# and after `hale test`, /tmp/depot-*-test-<pid> dirs remain (files purged)

# G5 — configured main locus
Toolchain::verify { target: "./gateway" }            # 0 findings with env-fed params

# 6.15 — actual wire error shapes
# curl http://127.0.0.1:8095/api/objects/docs/nope  -> {"NotFound":"object not found"} [404]
# curl -X POST .../api/objects (11 bytes into 10)   -> {"QuotaExceeded":"..."} [422]
```

---

*End of audit. `depot` certification at the time of writing (v2 control-plane/storage-node split):
9/9 seeds check; 6/6 test suites pass with silent stdout; `verify` 0 findings on `gateway` and
`node`; both binaries build; `hale fleet check ./fleet` derives `gw-0 -> nd-0, nd-1`;
`smoke_e2e.sh` 145 passed / 0 failed.*
