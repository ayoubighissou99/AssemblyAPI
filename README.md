# AssemblyAPI

The same small HTTP API written three times — in Python, Rust and ARM64 assembly —
to compare how fast each one is.

## The API

All three servers listen on `127.0.0.1` and return byte-for-byte identical responses.

| Implementation | Port |
| --- | --- |
| Python | 8001 |
| Rust | 8002 |
| Assembly | 8003 |

### `GET /health`

```json
{"status":"ok"}
```

### `GET /flights?from=ZRH&to=JFK`

Flights on a route, in the order they appear in `data/flights.csv`.
A route with no flights returns `count` 0 and an empty list.

```json
{"from":"ZRH","to":"JFK","count":3,"flights":[{"flight":"LX14","airline":"Swiss","depart":"13:10","arrive":"16:05","price_usd":742}, ...]}
```

### `GET /directions?from=ZRH&to=GVA`

Driving directions between two places from `data/directions.csv`.

```json
{"from":"ZRH","to":"GVA","distance_km":278,"duration_min":170,"steps":["Take A1 west toward Bern", ...]}
```

### Rules shared by all three

- The query string must be exactly `from=AAA&to=BBB`: two codes of three
  uppercase letters, in that order. Anything else returns
  `400 {"error":"expected ?from=AAA&to=BBB"}`.
- An unknown directions route returns `404 {"error":"route not found"}`.
- Any other path returns `404 {"error":"not found"}`.
- Only `GET` is specified.
- Every response carries the same three headers, in this order:
  `Content-Type: application/json`, `Content-Length`, `Connection: keep-alive`.
  Connections stay open until the client closes them.

## Data

The data is made-up sample data, not real schedules or routes.
Fields are separated by `;`, and direction steps by `|`.
Values must be plain ASCII without `"` or `\`, so no server needs JSON escaping.

- `data/flights.csv`: `from;to;flight;airline;depart;arrive;price_usd`
- `data/directions.csv`: `from;to;distance_km;duration_min;steps`

## Running

```sh
make build                                # builds the Rust and assembly servers

python3 python/server.py                  # Python, port 8001
./rust/target/release/server              # Rust, port 8002
./asm/build/server                        # Assembly, port 8003

python3 tests/conformance.py 8001 8002 8003   # check running servers against the spec
```

`tests/conformance.py` takes one or more ports. The first is checked against the
expected statuses and bodies; the rest must match it byte for byte.

## How each one is built

| | Python | Rust | Assembly |
| --- | --- | --- | --- |
| Source | `python/server.py` | `rust/src/main.rs` | `asm/server.s` |
| Dependencies | standard library | standard library | none, calls the kernel directly |
| Concurrency | one thread per connection | one thread per connection | one thread, `kqueue` event loop |
| Route lookup | dict | `HashMap` | linear scan of a table |
| JSON | `json.dumps` per request | formatted per request | prepared at build time, copied per request |

The assembly server targets macOS on Apple Silicon (ARM64) only. Its data tables
are generated from the CSV files by `asm/gen_data.py` during the build.
