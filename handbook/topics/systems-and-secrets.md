# Systems I/O, Bytes, Crypto, Secrets & Outbound HTTP (`Hale 0.54+`)

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [architecture-and-laws.md](architecture-and-laws.md) · [loci-and-packages.md](loci-and-packages.md) · [http-and-api.md](http-and-api.md) · [recipes/systems/](../recipes/systems/app/main.hl)

Use this node whenever a seed touches **filesystem I/O**, **binary `Bytes`**, **hashing/HMAC/hex/base64**, **`std::secret::Credential` / `Signer`**, or **outbound `std::http::request`**.

---

## 1. Secret Confinement & `Credential.reveal_text()` Taint Law (`0.44.0`)

Load secrets directly inside a **`@sealed`** locus via `std::secret` — **never** read secrets from environment variables into plain `String` bindings, pass them on CLI flags/child command lines, or pass raw secret strings across locus boundaries (DNA Architectural Engineering Standard):

```hale
@sealed
locus SignedClient {
    params {
        endpoint: String = "http://127.0.0.1:9000";
        access_key: String = "";
        secret: std::secret::Credential = std::secret::Credential { env_var: "S3_SECRET_KEY" };
    }
}
```

- **Sources & precedence (IMPORTANT GOTCHA, `hale #2538`):** `env_var` resolves once at `birth`; `vault: "slot-name"` resolves fresh on every privileged call (`$HALE_VAULT_DIR/<slot>` or `~/.cache/hale/vault/<slot>` locally, or `<HALE_VAULT_ADDR>/v1/secret/<slot>`). Missing source fails closed (`self.secret.ready() == false`, returns empty bytes). **Do NOT pass both `env_var:` and `vault:` on one `Credential` if you want env→vault fallback:** `Credential::__resolved()` checks `len(self.env_var) > 0` (the parameter name, not whether the env var has a value!), so setting `env_var: "MY_TOKEN"` disables `vault:` even when `MY_TOKEN` is unset. Instead, pick one source in a helper:
  ```hale
  fn operator_credential() -> std::secret::Credential {
      if len(std::env::var("DEPOT_OPERATOR_TOKEN")) > 0 {
          return std::secret::Credential { env_var: "DEPOT_OPERATOR_TOKEN" };
      }
      return std::secret::Credential { vault: std::env::var("HALE_SECRET_OPERATOR_TOKEN") };
  }
  ```
  *(Note: `Credential` accepts `env_var:` and `vault:` — including Habitat `[dna.secrets.*]` slots via `vault: std::env::var("HALE_SECRET_...")` — while `Signer` currently accepts `env_var:` and `key_file:`, `hale #2537`.)*
- **Prefer `std::secret::Signer` when you only need HMAC sign/verify (zero `reveal_text()` needed!):**
  - `std::secret::Signer` (`params { env_var: String; key_file: String; key: Bytes; decode: String }`) loads the key from `env_var` (or `key_file`) and exposes `.ready() -> Bool`, `.sign(Bytes) -> Bytes` (HMAC-SHA256), `.sign_512(Bytes) -> Bytes`, and `.verify(Bytes, Bytes) -> Bool` — failing closed (`ready() == false`, empty MAC, `verify == false`) when unset, without ever exposing key bytes!
  - Combine with `std::hex::encode` / `std::hex::decode` for signed presigned URLs or receipts, and test deterministically in `*_test.hl` by writing a temp file and passing `std::secret::Signer { env_var: "", key_file: tmp_key_path }`:

```hale
@sealed
locus TicketSigner {
    params {
        signer: std::secret::Signer = std::secret::Signer { env_var: "TICKET_SECRET" };
    }
    fn ready() -> Bool { return self.signer.ready(); }
    fn sign_hex(payload: String) -> String {
        if !self.signer.ready() { return ""; }
        let mac = self.signer.sign(std::bytes::from_string(payload));
        return if len(mac) == 0 { "" } else { std::hex::encode(mac) };
    }
    fn verify_hex(payload: String, sig_hex: String) -> Bool {
        if !self.signer.ready() || len(sig_hex) != 64 { return false; }
        let mac = std::hex::decode(sig_hex) or { return false; };
        return len(mac) == 32 && self.signer.verify(std::bytes::from_string(payload), mac);
    }
}
```
- **`Credential.reveal_text()` / `.reveal()` taint law (fixed in `0.44.0`):**
  - The revealed value MUST reach an **outbound wire write** (`std::http::ClientRequest.headers` / `.body`), a whole-value comparison (`matches`), or a `@secret` parameter in the **same statement**.
  - It may **NEVER** be `let`-bound, stored in a field, returned from a function, branched on, logged, or passed to `std::process`.
  - **Pure transforms allowed inside that single wire statement (`0.44.0+`):** string `+`, `std::bytes::from_string`, `std::crypto::sha256` / `sha512`, `std::crypto::hmac_sha256` / `hmac_sha384` / `hmac_sha512`, `std::hex::encode`, `std::text::base64::encode` / `url_encode`.
  - **Testing seam:** Keep pure signing logic testable with a helper `fn sigv4_auth_header(..., secret_key: String) -> String` (unit-tested with fake test vectors), and inline the `self.secret.reveal_text()` chain directly inside `std::http::request(ClientRequest { headers: ..., ... })` for live calls (see [recipes/systems/client/client.hl](../recipes/systems/client/client.hl)):

```hale
// Bearer token (same statement):
let resp = std::http::request(std::http::ClientRequest {
    method: "GET",
    url: parsed,
    headers: "Authorization: Bearer " + self.secret.reveal_text() + "\r\n",
    body: std::bytes::from_string(""),
}) or fail ClientError::Transport(err.detail);

// Basic-Auth & AWS SigV4 (pure crypto + hex/base64 directly inside the reveal statement!):
let resp = std::http::request(std::http::ClientRequest {
    method: "PUT",
    url: parsed,
    headers: "x-amz-date: " + amz_date + "\r\n"
        + "x-amz-content-sha256: " + payload_hash + "\r\n"
        + "Authorization: AWS4-HMAC-SHA256 Credential=" + self.access_key + "/" + scope
        + ", SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature="
        + std::hex::encode(
            std::crypto::hmac_sha256(
                std::crypto::hmac_sha256(
                    std::crypto::hmac_sha256(
                        std::crypto::hmac_sha256(
                            std::crypto::hmac_sha256(
                                std::bytes::from_string("AWS4" + self.secret.reveal_text()),
                                std::bytes::from_string(date_stamp),
                            ),
                            std::bytes::from_string(region),
                        ),
                        std::bytes::from_string("s3"),
                    ),
                    std::bytes::from_string("aws4_request"),
                ),
                std::bytes::from_string(string_to_sign),
            ),
        ) + "\r\n",
    body: body_bytes,
}) or fail ClientError::Transport(err.detail);
```

- **External CLI tools (`write_private`):** When a subprocess needs a token, use `self.secret.write_private(path)` (creates a mode-`0600` file outside git trees via `openat`, fails closed) and unlink it afterward.

---

## 2. Outbound HTTP Client (`std::http::request`)

```hale
let url = std::http::parse_url(raw_url) or fail ClientError::BadUrl(err.detail);
let resp = std::http::request(std::http::ClientRequest {
    method: "POST",
    url: url,
    headers: "Content-Type: application/json\r\nAccept: application/json\r\n",
    body: std::bytes::from_string(payload),
    follow_redirects: 3,    // optional; 0 returns 3xx as-is
    ca_file: "",            // optional PEM path for private CA ("" = system trust)
}) or fail ClientError::Transport(err.detail);

let status = resp.status;
let body_text = std::str::from_bytes(resp.body);
let ct = std::http::header(resp, "content-type");           // takes Request or Response (NOT .headers String!)
```

- **Placement (`Hale 0.54.0+`, `#2533`):** Place loci calling `std::http::request` on `cooperative(pool = edge) where async_io;`. Since `0.54.0`, DNS lookups inside `std::http::request`, TCP dials, and `std::net::resolve` — as well as `std::io::fs` and `std::io::file` calls — park their caller on `async_io` pools (~10 µs helper-thread handoff) so other work on the pool continues without warning. Only `std::process` and stdin still require a plain non-`async_io` pool (`cooperative(pool = work);`).

---

## 3. Crypto, Hex & Base64 (`std::crypto`, `std::hex`, `std::text::base64`)

All pure hash/HMAC/encoding calls have **no effects** (callable anywhere, including inside `reveal_text()`):

| Function | Signature | Notes |
|---|---|---|
| `std::crypto::sha256(b)` | `(Bytes) -> Bytes` | Also `sha512`, `sha1`, `blake2b`, `keccak256`, `crc32` |
| `std::crypto::sha256_file(path)` | `(String) -> Bytes fallible(IoError)` | Streams file directly from disk (`syscall`) |
| `std::crypto::hmac_sha256(key, msg)` | `(Bytes, Bytes) -> Bytes` | **Key first, message second!** Also `hmac_sha384`, `hmac_sha512` |
| `std::crypto::constant_time_eq(a, b)` | `(Bytes, Bytes) -> Bool` | Use for MAC/token comparison |
| `std::hex::encode(b)` | `(Bytes) -> String` | Lowercase hex (`""` for empty bytes) |
| `std::hex::decode(s)` | `(String) -> Bytes fallible(ParseError)` | Returns `Bytes` directly (NOT an enum!) |
| `std::text::base64::encode(b)` | `(Bytes) -> String` | Also `url_encode(b)` and `decode(s) -> Bytes` |

---

## 4. Binary Buffers (`Bytes` & `BytesBuilder`)

- Convert: `std::bytes::from_string(s) -> Bytes`, `std::str::from_bytes(b) -> String`.
- Inspect/slice: `len(b)` (builtin), `std::bytes::at(b, i) or ...`, `std::bytes::slice(b, lo, hi)`, `std::bytes::concat(a, b)`, `std::bytes::find_byte(b, byte, start)`.
- **Gotcha:** `std::bytes::from_int(n)` produces a **single byte** (low 8 bits), NOT a UTF-8 decimal string!
- **Accumulating binary data (`std::bytes::BytesBuilder`):**
  ```hale
  let b = std::bytes::BytesBuilder { initial_cap: 1024 };
  b.append_str("header\n");
  b.append(chunk);
  b.truncate(n);                      // 0.43.0+: keep first n bytes in place
  let out = b.finish() or fail ...;   // fallible(ClosureViolation)
  ```

---

## 5. Filesystem I/O & Mount-Sentinel Liveness (`std::io::fs`)

All 14 functions in `std::io::fs` (plus `std::io::file`'s open/read/write) now **park cleanly on `where async_io` pools as of `Hale 0.54.0` (`#2533`)**: a helper thread runs the syscall (~10 µs overhead, so a 4 KiB read takes ~24 µs vs ~13 µs) while the pool's other work continues, and `hale verify` emits **0 findings** without needing a separate `work` pool or wrapper locus.

- **CRITICAL suspension-point rule (`0.54.0+`):** Because a file or DNS call on an `async_io` pool parks the caller just like `std::time::sleep`, **other handlers of the same locus may run while the call is parked**. Always **re-read any locus field** you depend on after a file or DNS call rather than assuming a cached local still matches `self.<field>`.
- **What still needs a non-`async_io` pool:** `std::process` calls and stdin reads still block an `async_io` worker (`hale verify` warns on them) — place those loci on plain `cooperative(pool = work);`.

- **Infallible:** `file_exists(p) -> Bool`, `extension(p) -> String`.
- **Fallible (`IoError`):** `read_file(p)`, `read_bytes(p)`, `write_file(p, s)`, `write_bytes(p, b)`, `write_file_append(p, s)`, `file_size(p) -> Int`, `mkdir(d)` *(single level only!)*, `rename(a, b)`, `unlink(p)` *(files ONLY — refuses dirs!)*, `mktemp(prefix, suffix)`, `list_dir_count(d) -> Int`, `list_dir_at(d, i) -> String`.
- **No `rmdir`:** `std::io::fs` has no directory-removal function; tests purge payload files in `dissolve()`.
- **Atomic write & NAS mount-liveness pattern:**
  1. Never trust a mount directory existing (an unmounted mountpoint is just an empty local dir!). Require a sentinel file: `if !std::io::fs::file_exists(self.mount_dir + "/.mounted") { fail BackendError::BackendDown("unmounted"); }`.
  2. Stage temp writes in a directory on the **same filesystem** (`self.mount_dir + "/.staging/..."`), write full bytes, then `std::io::fs::rename(tmp, dst)` so `rename` stays atomic and never fails with `EXDEV` across mounts.
