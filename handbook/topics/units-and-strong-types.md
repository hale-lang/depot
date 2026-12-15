# Strong Types: Units, Quantities, Bounded Ranges & `distinct` IDs

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [data-and-codecs.md](data-and-codecs.md) · [collections-and-state.md](collections-and-state.md) · [architecture-and-laws.md](architecture-and-laws.md) · [recipes/fleet/proto/proto.hl](../recipes/fleet/proto/proto.hl)

**Idiomatic Hale never defaults to bare `Int` for domain identifiers, sizes, money, priorities, ports, status codes, or non-negative counters.** Hale's compile-time unit, quantity, affine-point, range, and `distinct` type system catches unit mismatches and out-of-range values at compile time and on JSON wire decode — with zero runtime overhead.

## 1. Choose the Right Strong Type Instead of Raw `Int`

| Domain concept | Don't write | Write this in Hale | Wire JSON |
|---|---|---|---|
| Identifier / handle (`job_id`, `card_id`) | `id: Int` | `type JobId = distinct Int;` *(or `distinct U64`)* | JSON integer (`U64` → digit string) |
| Byte size / quota / delta | `max_bytes: Int = 104857600` | `unit B; unit KiB = 1024 B; unit MiB = 1024 KiB;`<br>`type ByteCount = quantity Int in B;` (`100MiB`) | JSON integer (base unit `B`) |
| Money / basis points | `cents: Int` | `unit cent; unit USD = 100 cent; unit bp = 1 / 10000;`<br>`type Money = quantity Int in cent;` | JSON integer (base unit `cent`) |
| Bounded level / status / port | `priority: Int` | `type PriorityLevel = Int { range: 1..=10; }`<br>`type Port = U64 { range: 1..65536; }` | JSON integer (**rejects out-of-range on decode!**) |
| Non-negative counter | `count: Int` | `type ItemCount = Int { range: 0..1_000_000_000; }` | JSON integer (`fits in: u32`) |
| Elapsed time / delay / deadline | `delay_ms: Int` | Built-in **`Duration`** (`100ms`, `5s`, `1min`) & **`Time`** | JSON integer (`ns`) / RFC 3339 (`Time`) |
| Temperature / tick price ladder | `price: Int` | `type Price = point Tick;` (`{ origin: ...; }`) | JSON integer |

## 2. Units & Quantities (`unit`, `quantity`, Rounding Policies)

Widening (`4KiB` → `ByteCount` in `B`) is automatic and exact; narrowing (`ByteCount` → `KiB` or `Money in 1/10000 cent` → `cent`) **requires an explicit rounding policy** either at the call site (`.in(u) or floor|ceil|trunc|half_up|half_even`) or on a boundary type (`{ round: half_even; }`):

```hale
unit B;
unit KiB = 1024 B;
unit MiB = 1024 KiB;

type ByteCount = quantity Int in B;
type WholeKiB  = ByteCount in KiB { round: ceil; }

unit cent;
unit USD = 100 cent;
unit bp  = 1 / 10000;

type Money  = quantity Int in cent;
type Ledger = quantity Int in cent { round: half_even; }

fn example(data: String) {
    let sz: ByteCount = len(data) * 1B;     // Int -> quantity by multiplying by unit
    let blocks: WholeKiB = sz;              // rounds up automatically via WholeKiB's ceil policy
    let raw_bytes: Int = sz / 1B;           // Quantity / Quantity -> plain Int count
    let (kib, rem) = sz.split(KiB);         // lossless split: (Int, ByteCount remainder)

    let fee = 1_234_567USD * 3bp;           // exact fractional denomination (no premature rounding!)
    let paid: Ledger = fee;                 // 37037cent via Ledger's half_even policy
}
```

### Critical Unit & Quantity Rules (Compiler-Verified on Hale 0.45)
1. **The `0B` / `0b` lexer trap:** Hale's lexer parses `0B` and `0b...` as binary integer prefixes (`lex error: empty digits in numeric literal`). **Spell zero bytes as `0KiB`** (or `0 * 1B`), never `0B` or `0byte`! Non-zero literals (`1B`, `10B`, `4KiB`, `100MiB`) and `-7B` all lex cleanly.
2. **No space in expression literals:** Write `4KiB`, `100MiB`, `250ms` with no space in expressions; whitespace is optional only in declarations (`unit KiB = 1024 B;`).
3. **Never shadow builtin type names:** `Bytes` is the binary buffer primitive, so name your byte quantity `ByteCount` (not `Bytes`).
4. **Cross-seed unit literals:** When Layer-0 `proto/` declares `unit B; unit KiB = 1024 B; unit MiB = 1024 KiB;`, any importing seed can write `0KiB`, `10B`, `100MiB`, and `len(data) * 1B` directly without qualifying the unit suffix. Use `proto::WholeKiB(sz) or floor` to cast through an imported boundary/redenominated type.
5. **`closure` conservation works on quantities directly:**
   ```hale
   closure quota_conserved {
       self.total_used ~~ self.bytes_added - self.bytes_removed within 0KiB;
       epoch tick;
   }
   ```
6. **Unsigned `U64` base:** Write `type Wei = quantity U64 in wei;`, `type Nonce = distinct U64;`, `type Port = U64 { range: 1..65536; }`. `Int` and `U64` never mix implicitly (`U64::from_int(n)`). On JSON wire, `U64` encodes as a **string of digits** (avoiding JS 53-bit precision loss), whereas `Int`-based quantities/IDs/ranges encode as **JSON integers**.

## 3. `distinct` Identities & Bounded Ranges (`{ range: ...; }`)

```hale
type JobId         = distinct Int;
type PriorityLevel = Int { range: 1..=10; }          // inclusive [1, 10] -> fits in u8
type ItemCount     = Int { range: 0..1_000_000; }    // half-open [0, 1_000_000) -> fits in u32
type SeqNo         = distinct Int { range: 0..65536; } // distinct + bounded!
```

- **Construct & unwrap:** `let id = JobId(n);`, `let raw: Int = Int(id);`. Arithmetic like `id + id` is a compile error.
- **Narrowing policies on ranges:** Every runtime `Int -> Range` conversion must declare a policy:
  - `or clamp` (clamps to nearest bound — ideal for counters & status codes)
  - `or wrap` (modulo range width — ideal for `SeqNo` ring indices)
  - `or <fallback>` (substitutes a valid in-range default)
  - `or raise` / `or handler(err)` (propagates `RangeError`)
- **Free wire validation:** `T::api_decode(...)` and `T::from_json(...)` automatically reject JSON integers outside a field's `{ range: ...; }` with a `JsonError` — no hand-written bounds-check boilerplate needed!
- **Collections & HTTP compatibility (Hale 0.45):**
  - `@form(hashmap)` `indexed_by id` accepts `distinct Int` (`CardId`, `JobId`) directly.
  - `http::Rest` route params (`GET /api/cards/{id}`) bind `distinct Int` fields directly.
  - **`@form(heap)` `ordered_by` limitation:** Currently accepts only `Int`, `Float`, `String`, `Time`, or `Duration` (not a `range` or `distinct Int`). Use native **`Duration`** (e.g. `target_delay: Duration` — `100ms` hot vs `10s` cold) or **`Time`** for priority/deadline heaps!

## 4. Auditing Every Unit & Narrowing in CI (`hale check --units`)

Run `hale check --units <seed>` (or `--units --json`) to inspect every declared quantity, range, hardware fit (`u8`/`u16`/`u32`), `i64` headroom, and narrowing policy across a seed:

```sh
hale check --units ./proto
```

Example output (from [recipes/fleet/proto/proto.hl](../recipes/fleet/proto/proto.hl)):

```text
units: 4 declarations, 4 narrowings

proto.hl:11:1  type Fee = quantity Int in cent
    kind         : quantity
    denomination : cent, fixed by its own `in`
    headroom     : ±9223372036854775807 cent (92233720368547758 USD)

proto.hl:14:1  type JobId = distinct Int
    kind         : identity

proto.hl:17:1  type PriorityLevel = Int { range: 1..=10; }
    kind         : range of Int
    range        : 1..11
    fits in      : u8
```
