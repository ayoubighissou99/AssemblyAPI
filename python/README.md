# The Python server

The API written in Python, using only the standard library. It listens on
`127.0.0.1:8001`. Everything is in `server.py`, about 110 lines.

```sh
python3 python/server.py      # from the repository root
curl 'http://127.0.0.1:8001/flights?from=ZRH&to=JFK'
```

## Overview

```mermaid
flowchart TD
    csv["data/*.csv"]
    load["load_flights, load_directions: run once at startup"]
    dicts["FLIGHTS and DIRECTIONS dictionaries, keyed by route"]
    client["Client connects"]
    server["ThreadingHTTPServer: starts one thread per connection"]
    handler["Handler.do_GET: the standard library has parsed the request"]
    route{"route: what does the path start with?"}
    query{"Does the query match the pattern?"}
    lookup["Look up the route in the dictionary"]
    dumps["json.dumps builds the body"]
    fixed["A fixed answer, built once at startup"]
    send["do_GET writes the status line, 3 headers and the body. The connection stays open for the next request"]

    csv --> load
    load --> dicts
    dicts -.-> lookup
    client --> server
    server --> handler
    handler --> route
    route -->|"/health"| fixed
    route -->|"anything else: 404"| fixed
    route -->|"/flights? or /directions?"| query
    query -->|"no: 400"| fixed
    query -->|"yes"| lookup
    lookup -->|"directions route missing: 404"| fixed
    lookup -->|"found"| dumps
    dumps --> send
    fixed --> send
```

## How it works

### 1. Loading the data (once, at startup)

`load_flights` and `load_directions` read the CSV files in `data/` and build
two dictionaries, both keyed by the route as a pair of codes:

```python
FLIGHTS[("ZRH", "JFK")]     # a list of flights, each a dict
DIRECTIONS[("ZRH", "GVA")]  # one dict: distance, duration, steps
```

After this, the files are never read again. A lookup by route is a single
dictionary access.

### 2. Deciding the answer (`route`)

`route` takes the request target, such as `/flights?from=ZRH&to=JFK`, and
returns a status code and a JSON body. It contains all the API's rules and
knows nothing about sockets or HTTP, so it is easy to read and to test:

- `/health` returns the fixed health answer.
- `/flights?...` and `/directions?...` check the query against the regular
  expression `from=([A-Z]{3})&to=([A-Z]{3})`. `fullmatch` requires the whole
  query to match, so extra or reordered parameters give `400`.
- Flights for an unknown route are an empty list; directions for an unknown
  route are a `404`.
- Anything else is a `404`.

The JSON is produced by `json.dumps` on every request. The four answers that
never change (`HEALTH`, `BAD_QUERY`, `NOT_FOUND`, `NO_ROUTE`) are built once.

### 3. Speaking HTTP (`Handler`)

`BaseHTTPRequestHandler`, from the standard library, reads and parses the
request. The server only supplies `do_GET`, which calls `route` and writes the
status line, three headers and the body.

Three settings are there so that the responses match the other two servers
byte for byte and stay fast:

- `protocol_version = "HTTP/1.1"` keeps connections open between requests.
  The default closes the connection after every response.
- `send_response_only` is used instead of the usual `send_response`, which
  would add `Server` and `Date` headers that the other servers do not send.
- `wbufsize = -1` buffers the output so the headers and body leave together.
  Unbuffered, they would be sent separately, which on some systems delays the
  second part by tens of milliseconds.

`log_message` is overridden to do nothing; printing a line per request would
dominate the benchmark.

### 4. Handling many clients (`ThreadingHTTPServer`)

`ThreadingHTTPServer` starts a new thread for every connection. Each thread
serves its client's requests one after another until the client disconnects.

Python runs only one thread's Python code at a time, so the threads take turns
rather than using several CPU cores. That is the main reason this server is the
slowest of the three under load: about 36 microseconds of its own CPU time per
request, against 2 for Rust and 0.4 for assembly.
