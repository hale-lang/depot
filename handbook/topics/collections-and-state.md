# Collections & Stateful Storage

Related nodes: [HANDBOOK.md](../HANDBOOK.md) · [units-and-strong-types.md](units-and-strong-types.md) · [data-and-codecs.md](data-and-codecs.md) · [loci-and-packages.md](loci-and-packages.md) · [recipes/crud/main.hl](../recipes/crud/main.hl)

Hale has no `Vec<T>` or `HashMap<K, V>` value types. Choose by where the collection lives:
- **Inside a `locus` (stateful store, dynamic table, queue):** use a `@form(...)` locus.
- **Inside a `type` record (wire JSON array, value data):** use `bounded[T; N]` or fixed `[T; N]`.

## 1. `@form` Collection Loci (One `@form` per Locus)

| Form | Declaration | Key Methods (`*` = `fallible`, needs `or`) | Iteration |
|---|---|---|---|
| **`@form(hashmap)`** | `capacity { pool entries of T indexed_by k; }` | `set(v)`, `get(k)*`, `has(k) -> Bool`, `remove(k)* -> ()`, `len()`, `is_empty()` | `for e in m.entries { ... }` |
| **`@form(vec)`** | `capacity { heap items of T; }` | `push(x)`, `get(i)*`, `set(i, x)*`, `pop()*`, `len()`, `is_empty()`, `clear()`, `truncate(n)`, `sort()`, `sort_by(cmp)` | `for x in v.items { ... }` |
| **`@form(set)`** | `capacity { pool items of T indexed_by k; }` | `insert(v)`, `contains(k) -> Bool`, `remove(k)*`, `len()`, `is_empty()` | — |
| **`@form(lru_cache, cap = N)`** | `capacity { pool entries of T indexed_by k; }` | `put(v)`, `get(k)*`, `contains(k)`, `remove(k)*`, `len()`, optional `fn on_evict(k, v)` | — |
| **`@form(ring_buffer, cap = N)`** | `capacity { pool events of T; }` | `push(x) -> Bool` (`false` if full), `pop()*`, `len()`, `is_full()` | — |
| **`@form(heap)`** | `capacity { heap jobs of T ordered_by min\|max f; }` | `push(v)`, `pop()*`, `peek()*`, `len()`, `is_empty()`, `clear()` | Drain with `while !q.is_empty()` |

### Keyed CRUD Table Pattern (`@form(hashmap)`) — Replaces Linear Scans & Delete Loops

```hale
type Card { id: Int; title: String; }

@form(hashmap)
locus CardTable {
    capacity { pool entries of Card indexed_by id; }
}

// Usage inside a store locus (`params { table: CardTable = CardTable { }; }`):
self.table.set(card);                              // insert or update keyed by card.id
let mut c = self.table.get(id) or fail NotFound;   // copy out
c.title = "Updated";
self.table.set(c);                                 // compiler optimizes write-back in place!
self.table.remove(id) or fail NotFound;            // statement! remove returns `() fallible(KeyError)`
for item in self.table.entries { ... }             // O(cap) single-pass iteration (always `.entries`)
```

- **Infallible vs fallible:** `hashmap.set(v)`, `vec.push(x)`, `heap.push(v)`, `set.insert(v)`, `lru.put(v)`, `ring.push(x) -> Bool` are **INFALLIBLE** (drop any `or` clause!). Only `*`-marked methods (`get`, `remove`, `pop`, `peek`, `vec.set(i, x)`) are `fallible` and require `or`.
- **Keys & wrapper records:** `indexed_by` requires an `Int`, `distinct Int`, or `String` field on the stored record. When caching or indexing a value that lacks its own key field, wrap it: `type SeenPut { idempotency_key: String; object_id: String; }`.
- **Heap ordering (`@form(heap)` `ordered_by min|max`):** Accepts `Int`, refined `Int` (`Int { range: ... }`, `distinct Int`, `quantity Int in ...` since `0.50.0`), `Float`, `String`, `Time`, or `Duration` (not `U64`).
- **Iteration asymmetry (`lru_cache` / `set`):** Only `hashmap` (`.entries`) and `vec` (`.items`) support `for`-iteration (ALWAYS `.entries`/`.items` regardless of slot name). **`@form(lru_cache)` has NO iteration** — you cannot sweep/invalidate by prefix; invalidate per exact key (or track keys separately).
- **Avoid `hot-path copy` warnings under `hale verify`:** Pushing a loop variable aliasing a `@form` cell (`for c in self.table.entries { out.cards.push(c) or discard; }`) triggers `hale verify`'s `hot-path copy` advisory because `c` is still reachable by the map. Hand `push`/`set` a **fresh helper call result** instead (`fn copy_card(c: Card) -> Card { return Card { id: c.id, ... }; }` then `out.cards.push(copy_card(c)) or discard;`) — see [recipes/tower/core/store.hl](../recipes/tower/core/store.hl).
- Never call `len(table)` or `len(vec)` — `@form` loci use **`.len()`**!

### Quick Snippets: `@form(vec)`, `@form(heap)`, `@form(lru_cache)`, `@form(ring_buffer)`

```hale
@form(vec)
locus Journal {
    capacity { heap items of Entry; }        // push(e), get(i) or ..., len(), for e in self.items
}

@form(heap)
locus PriorityQueue {
    capacity { heap jobs of Job ordered_by min target_delay; }  // push(j), pop() or ..., peek() or ...
}

@form(lru_cache, cap = 256)
locus IdempotencyCache {
    capacity { pool entries of SeenKey indexed_by key; }     // put(k), get(k) or ..., contains(k)
}

@form(ring_buffer, cap = 64)
locus AuditRing {
    capacity { pool events of AuditEvent; }                  // push(ev) -> Bool, pop() or ..., len()
}
```

## 2. Inline Bounded Lists (`bounded[T; N]`)

Use `bounded[T; N]` for variable-length lists inside `type` records (JSON arrays, wire payloads):

```hale
type Board {
    next_id: Int = 1 `json:"next_id"`;
    cards: bounded[Card; 128] `json:"cards"`;   // NO `= []` default — always starts empty!
}
```

- **Methods (NOT free functions, NOT `xs[i]`):**
  - `xs.count()` — live element count (NEVER `len(xs)`!)
  - `xs.push(v) or discard` / `or raise` / `or fail ...` (`fallible(CapacityError)`)
  - `xs.at(i) or fallback` (`fallible(IndexError)`)
  - `xs.set(i, v) or discard` (`fallible(IndexError)`)
  - `xs.clear()`, `xs.truncate(n)`
  - `for item in xs { ... }`
- Local bounded list: `let mut tags: bounded[String; 8] = [];`.
- Wire JSON map inside a `type`: `checks: bounded[Check; 16] indexed_by name;` serializes as a JSON object keyed by `name`.
- *Stack safety (`0.43.0+`):* Large `bounded` copies (>8 KiB) automatically allocate in the arena rather than the 64 KiB coroutine stack, and every coroutine stack carries a guard page.

## 3. Fixed Arrays (`[T; N]`)

- `let xs = [1, 2, 3];`, `let zeros = [0; 8];`, `xs[i]`, `len(xs)`, `for x in xs { ... }`.
- `N` must be a compile-time integer literal.
