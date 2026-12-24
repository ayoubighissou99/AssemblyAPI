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

Each folder has its own README explaining how that server works:
[python/](python/README.md), [rust/](rust/README.md), [asm/](asm/README.md).

The assembly server targets macOS on Apple Silicon (ARM64) only. Its data tables
are generated from the CSV files by `asm/gen_data.py` during the build.

## Benchmark

```sh
bench/run.sh
```

The script builds the servers, runs the conformance test, then load-tests each
endpoint on each server with ApacheBench (`ab`, included with macOS).

To redraw the charts below from a new run:

```sh
bench/run.sh > bench/results.md
python3 bench/plot.py
```

### Results

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="bench/results-dark.svg">
  <img src="bench/results-light.svg" alt="Bar charts comparing the three servers. Requests per second: Python 17,839, Rust 27,066, Assembly 27,642. CPU in the server's own code, in microseconds per request: Python 35.4, Rust 2.1, Assembly 0.5. CPU in the kernel, in microseconds per request: Python 51.4, Rust 30.9, Assembly 26.5.">
</picture>

Each bar is the mean of the three endpoints. The full numbers:

Apple M1 Pro (8 cores), macOS, Python 3.13.3, Rust 1.95.0.
200,000 requests over 64 keep-alive connections from 4 `ab` processes, per measurement.

| Endpoint | Server | Requests/sec | p99 latency (ms) | User CPU per request (µs) | System CPU per request (µs) |
| --- | --- | ---: | ---: | ---: | ---: |
| `/health` | Python | 19198 | 11 | 31.6 | 51.2 |
| `/health` | Rust | 27012 | 3 | 1.5 | 31.2 |
| `/health` | Assembly | 27402 | 3 | 0.4 | 26.5 |
| `/flights` | Python | 16729 | 12 | 38.1 | 51.5 |
| `/flights` | Rust | 27031 | 3 | 2.6 | 31.1 |
| `/flights` | Assembly | 27710 | 3 | 0.7 | 26.7 |
| `/directions` | Python | 17589 | 11 | 36.5 | 51.6 |
| `/directions` | Rust | 27155 | 3 | 2.3 | 30.4 |
| `/directions` | Assembly | 27815 | 3 | 0.5 | 26.3 |

User CPU is time spent in the server's own code. System CPU is time the kernel
spent on its behalf, mostly reading and writing sockets.

### Reading the results

- **In its own code, assembly is about 4 times cheaper than Rust and about 55
  times cheaper than Python** (`/flights`: 0.7 µs, 2.6 µs and 38.1 µs of user
  CPU per request).
- **That barely shows in requests per second.** Rust and assembly both stop at
  about 27,000 requests/sec, and that is the machine's limit, not theirs:
  loading both servers at once still gives about 27,500 in total, with the
  kernel's loopback networking saturated. Python is the only server slow enough
  to be the bottleneck itself.
- **The kernel dominates.** Even for assembly, over 97% of the CPU time per
  request is system time. Once the language overhead is as small as Rust's,
  removing the rest of it changes the total by only a few microseconds.

### Caveats

- The comparison is not purely about language. The assembly server uses an
  event loop and prepares its JSON at build time; Python and Rust use a thread
  per connection and build JSON on every request. See "How each one is built".
- Client and servers share one machine and talk over loopback. Over a real
  network, or with handlers that do real work, the gaps would look different.
- These are single runs. Throughput varied by a few percent between runs.
