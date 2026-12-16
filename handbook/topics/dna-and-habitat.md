# Autonomous Organisms (`dna`) & Infrastructure (`habitat`) (`Hale 0.46.0`)

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [architecture-and-laws.md](architecture-and-laws.md) · [systems-and-secrets.md](systems-and-secrets.md) · [web-ui-and-habitat-face.md](web-ui-and-habitat-face.md)

Use this node as a **Tier-1 map** when working on a Hale **organism** (`dna/org/`, `hale dna`, `hale habitat`). If you are building a regular service or CLI, stay at `core/` + `app/` (`main locus`) or `fleet/` (`fleet locus`) — **plain Hale programs need no habitat or DNA!**

---

## 1. Choosing the Right Altitude

| Altitude | When to use it | Verified by |
|---|---|---|
| **1–2. `core/` + `app/` (`main locus`)** | Single service / CLI with `@sealed` state, `api` surface, and compile-time `claims` | `hale test ./core && hale verify ./app` |
| **3. `fleet/` (`fleet locus`)** | Multi-binary system sharing typed cross-binary `bus` topics & fleet claims | `hale fleet check ./fleet` |
| **4. `dna/` + `hale habitat`** | Self-governing **organism**: durable Postgres `record`, NATS `nerves`, reviewed worktree proposals, automated `legs` workers, and habitat-managed Postgres/NATS/Prometheus/Forgejo | `hale habitat status`, `hale dna dev` |

---

## 2. DNA Anatomy (Mental Map)

| Term | What it is | Key detail |
|---|---|---|
| **Habitat** | Root control-plane organism (`hale habitat up`) running Docker Compose backends (Postgres `memory`, NATS `nerves`, Prometheus `senses`, Forgejo forge) with its own TLS 1.3 CA | One or more named habitats per machine (`hale habitat list`, `hale habitat use <name>`, `HALE_HABITAT`) |
| **Genome** | Git repo containing the application (`heart`), org config (`dna/org/`), and `vendor/dna` | Grafted into a habitat via `hale habitat graft <dir \| sapling>` |
| **Record & Memory** | Append-only audit log (`record_rows`) + operational Postgres state (`dna_<identity>`) | Separate DB roles: `owner`, `spine`, `head` |
| **Nerves** | NATS JetStream broker (`DNA_<ID>`) relaying row-ID notifications | **Row-first persistence:** rows land in Postgres *before* NATS notifies |
| **Head & Face** | Edge HTTP/Unix API (`dna/api/`) + browser UI (`dna/face/`) | Handles sessions/principals/receipts; **never** executes workflows |
| **Body & Spine** | Host supervisor (`hale dna dev` / `hale dna run`) holding the record lease and executing workflows | **One store per step:** every workflow step targets exactly one store (`record`, `forge`, `genome`, `graph`, `nerves`, `memory`) |
| **Legs, Hat, Hands, Voice** | Stateless workers (`hale dna work`) claiming attempts through the head, assembling a content-addressed `hat`, calling sandboxed `hands`, and routing models via `voice` | Editor workers get strictly `read`/`edit`/`format`/`check` — `dna/org/law.hl` forbids direct commit/deploy at compile time |
| **Heart** | Your supervised Hale application | Publishes `<org>.app.<name>.<event>` over NATS; isolated from DNA schema & vault |
| **Senses & Reflexes** | Prometheus scraping `/metrics` + restart daemon on `dna_instance_up == 0` | Single rule (`instance.down` → restart); no rollback logic in reflexes |
| **Skin** | Vault slots (`~/.cache/hale/vault` or `HALE_VAULT_ADDR`), DB/NATS role separation, OIDC, and `std::secret::Credential` | Model keys live in vault slots (`hale dna secret set`), never shell env vars |

---

## 3. Essential `0.44.0` Operator & Harness Commands

```sh
# Bootstrap or inspect local / remote habitat
hale habitat up --name homelab                # or: hale habitat up --host rack-a --name lab
hale habitat graft ./my-service               # attach child organism + allocate DB/NATS/Forgejo
hale habitat status                           # shows allocations, personas, TLS CA, and `forge` line

# Run & submit work to a grafted organism
hale dna dev my-service
hale dna task create --as alice "add /healthz endpoint"

# Head-issued delegate keys for headless harnesses / legs (0.44.0+)
hale dna key new --role delegate --position dev --name ci-runner   # prints hk1_... once
hale dna key list                                                   # names only (never digests)
hale dna key revoke ci-runner                                       # immediate refusal on next request
hale dna work --key-slot my-delegate-key                            # or HALE_DNA_KEY_SLOT
```

- **Delegate key scope (`0.44.0`):** A `delegate` key carries identity only (permissions are evaluated live from the record on every request) and is scoped to a single position's subtree (`unfold` edges) — claims inside that subtree are admitted, outside are refused.
- **Upgrade secret preflight (`0.45.0+`):** `hale habitat organism upgrade` draws newly declared secrets before starting the new revision and stops naming any missing slot instead of letting `body` fail at runtime.
- **Org-chart `thoughts` layer (`0.46.0+`):** Positions can record directional priorities directly over MCP via `Commands::set_goal` (on a direct report, max 3), `Commands::file_concern` (with the direct parent, max 3), `Commands::add_initiative` (own position, max 5), `drop_thought`, and `thoughts`. Every compiled hat now includes a `thoughts` layer between `hat` and `task` — **always select hat layers by `layer` name, never by positional index!**
- **Secret hygiene (`0.43.0+`):** `hale dna secret set` warns if piped input still ends in trailing whitespace or an extra newline (a bearer token containing a newline is refused on presentation).
- **TLS (`ca.pem`):** Habitat memory (Postgres), nerves (NATS), Forgejo, and Face speak TLS 1.3 only against `<habitat>/tls/ca.pem` (`hale habitat tls` prints the CA path; pass `ca_file:` on `std::http::ClientRequest` when dialing habitat services directly from Hale).
