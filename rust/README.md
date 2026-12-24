# The Rust server

The API written in Rust, using only the standard library (no crates). It
listens on `127.0.0.1:8002`. Everything is in `src/main.rs`, about 190 lines.

```sh
make rust                         # from the repository root
./rust/target/release/server
curl 'http://127.0.0.1:8002/flights?from=ZRH&to=JFK'
```

## Overview

```mermaid
flowchart TD
    csv["data/*.csv, copied into the program at compile time"]
    load["Api::load: runs once at startup"]
    maps["flights and directions hash maps, keyed by route"]
    client["Client connects"]
    main["main: starts one thread per connection"]
    handle["handle: read bytes until a full request has arrived"]
    route{"Api::route: what does the path start with?"}
    query{"parse_query: is the query valid?"}
    lookup["Look up the route in the hash map"]
    json["flights_json or directions_json builds the body"]
    fixed["A fixed answer"]
    send["handle sends the status line, 3 headers and the body in one write. The connection stays open for the next request"]

    csv --> load
    load --> maps
    maps -.-> lookup
    client --> main
    main --> handle
    handle --> route
    route -->|"/health"| fixed
    route -->|"anything else: 404"| fixed
    route -->|"/flights? or /directions?"| query
    query -->|"no: 400"| fixed
    query -->|"yes"| lookup
    lookup -->|"directions route missing: 404"| fixed
    lookup -->|"found"| json
    json --> send
    fixed --> send
```

## How it works

### 1. The data is inside the program

```rust
const FLIGHTS_CSV: &str = include_str!("../../data/flights.csv");
```

`include_str!` copies the CSV files into the program when it is compiled. The
finished binary needs no data files next to it, and changing the data means
rebuilding.

### 2. Loading the data (`Api::load`, once at startup)

`Api::load` splits the CSV text into lines and fields and fills two hash maps,
both keyed by the route as a pair of codes:

```rust
flights:    HashMap<(&str, &str), Vec<Flight>>
directions: HashMap<(&str, &str), Directions>
```

`Flight` and `Directions` are plain structs. Their text fields are `&'static
str`: they point straight into the CSV text embedded in the program, so no
text is copied.

### 3. Deciding the answer (`Api::route`)

`route` takes the request target, such as `/flights?from=ZRH&to=JFK`, and
returns a status line and a JSON body. It holds all the API's rules:

- `/health` returns the fixed health answer.
- `/flights?...` and `/directions?...` pass the query to `parse_query`. A
  malformed query gives `400`.
- Flights for an unknown route are an empty list; directions for an unknown
  route are a `404`.
- Anything else is a `404`.

`parse_query` accepts exactly `from=AAA&to=BBB`. It strips `from=`, takes
three characters, strips `&to=`, and checks that both codes are three
uppercase letters. Each step returns `None` on failure, and the `?` operator
passes that straight back to the caller.

### 4. Writing JSON by hand (`flights_json`, `directions_json`)

The standard library has no JSON support, and this server uses no crates, so
the JSON is written with `format!` and `write!`. That is safe here only
because the data is guaranteed to contain no `"` or `\` characters, which
would otherwise need escaping. The JSON is built again on every request.

### 5. Serving a connection (`handle`)

`handle` runs once per connection and loops until the client disconnects:

1. Read whatever bytes have arrived and add them to `pending`.
2. While `pending` contains a blank line (`\r\n\r\n`), which marks the end of
   a request's headers:
   - take the second word of the first line as the target,
   - call `route`,
   - send the status line, three headers and body with a single `write_all`,
   - remove that request from `pending`.
3. If `pending` grows past 8 KB without a complete request, drop the
   connection.

Collecting bytes in `pending` means a request split across several reads, or
several requests arriving together, are both handled correctly.

### 6. Handling many clients (`main`)

`main` loads the data, opens the listening socket, and starts a new thread
for every connection, each running `handle`.

All threads need to read the same `Api`. `Box::leak` gives it the `'static`
lifetime, meaning it lives until the program exits, so every thread can hold a
plain reference to it without any locking or reference counting. Nothing ever
changes the data after startup, which is what makes sharing it this freely
safe.

Unlike Python's threads, these run truly in parallel across CPU cores.
