# The assembly server

The API written in ARM64 assembly for macOS on Apple Silicon. It listens on
`127.0.0.1:8003` and uses no libraries: every interaction with the outside
world is a direct request to the macOS kernel.

```sh
make asm              # from the repository root
./asm/build/server
curl 'http://127.0.0.1:8003/flights?from=ZRH&to=JFK'
```

## Overview

The names in the boxes are labels in `server.s`.

```mermaid
flowchart TD
    start["_main: create the listening socket and the kqueue"]
    wait["event_loop: ask the kernel which sockets are ready"]
    which{"Which socket is ready?"}
    accept["accept the new connection, then watch_socket"]
    read["client_ready: add what arrived to the client's buffer"]
    serve{"serve_requests: is there a complete request?"}
    close["close_client: close the socket"]
    path{"handle_request: what does the path start with?"}
    query{"parse_query: is the query valid?"}
    fixed["send_fixed: take a stored answer"]
    lookup["flights or directions: find the route in the data table"]
    json["send_json: build the headers"]
    send{"send_parts: did the whole answer fit in the socket?"}
    blocked["client_blocked: watch for room in the socket instead"]

    start --> wait
    wait --> which
    which -->|"the listening socket"| accept
    accept --> wait
    which -->|"a client socket"| read
    read -->|"nothing to read, the client left"| close
    close --> wait
    read -->|"got some text"| serve
    serve -->|"no, wait for the rest"| wait
    serve -->|"yes"| path
    path -->|"/health"| fixed
    path -->|"anything else: 404"| fixed
    path -->|"/flights? or /directions?"| query
    query -->|"no: 400"| fixed
    query -->|"yes"| lookup
    lookup -->|"directions route not in the table: 404"| fixed
    lookup -->|"found"| json
    fixed --> send
    json --> send
    send -->|"yes, look for the next request"| serve
    send -->|"no"| blocked
    blocked --> wait
    which -->|"a socket that has room again"| serve
```

## Files

| File | What it is |
| --- | --- |
| `server.s` | The server. All the logic is here. |
| `gen_data.py` | Runs during the build. Turns the CSV data into assembler tables. |
| `build/data.s` | The generated tables. Not committed; recreated by `make asm`. |
| `build/server` | The finished program, about 36 KB. |

`make asm` runs `gen_data.py` to produce `build/data.s`, then has `clang`
assemble `server.s` and `build/data.s` and link them into `build/server`.
`clang` is only used as the assembler and linker; no C is involved.

## Three things to know before reading `server.s`

**Registers.** The CPU has 31 general-purpose 64-bit registers, `x0` to `x30`.
They are the only "variables" assembly has. `w0` means the lower 32 bits of
`x0`. The server keeps its long-lived state in `x19` to `x28`; the comment at
the top of `server.s` lists what each one holds.

**System calls.** A program cannot touch the network by itself. It asks the
kernel, by putting a call number in `x16`, the arguments in `x0` to `x5`, and
executing `svc #0x80`. The result comes back in `x0`. If the call failed, the
CPU's carry flag is set, and `b.cs` ("branch if carry set") jumps to the error
handling. Opening a socket looks like this:

```asm
mov     x0, #AF_INET        // argument 1
mov     x1, #SOCK_STREAM    // argument 2
mov     x2, #0              // argument 3
mov     x16, #SYS_socket    // which system call
svc     #0x80               // enter the kernel
b.cs    fatal               // carry set means it failed
mov     x19, x0             // keep the result: the new socket
```

**Functions.** `bl name` ("branch with link") jumps to `name` and stores the
return address in `x30`; `ret` jumps back to it. A function that calls another
function must first save `x30` on the stack (`stp x29, x30, [sp, #-16]!`) and
restore it before returning (`ldp x29, x30, [sp], #16`).

## How the server runs

### 1. Startup (`_main`)

Six system calls set everything up:

1. `socket` creates a TCP socket.
2. `setsockopt` with `SO_REUSEADDR` lets the server restart immediately on the same port.
3. `bind` attaches the socket to `127.0.0.1:8003`. The address is the
   16-byte `listen_address` constant near the end of the file.
4. `fcntl` with `O_NONBLOCK` makes reads and writes return at once instead of
   waiting. Accepted connections inherit this setting.
5. `listen` starts accepting connections.
6. `kqueue` creates an event queue, described next.

### 2. The event loop (`event_loop`)

The server is a single thread, yet it serves many connections at once. It does
this with `kqueue`, a kernel feature: the server gives the kernel a list of
sockets to watch, then asks "which of these have data waiting?" and sleeps
until at least one does.

```
event_loop:   ask the kernel for sockets that are ready (kevent)
next_event:   for each ready socket:
                is it the listening socket?
                  yes -> accept the new connection and start watching it
                  no  -> a client sent something (client_ready):
                           read it into that client's buffer
                           nothing to read? the client left: close the socket
                           otherwise: serve_requests
              back to event_loop
```

The kernel answers with a list of 32-byte records, one per ready socket. The
loop needs two fields of each: the socket's number, and whether the socket has
data to read or room to write.

`watch_socket` is the small function that changes the watch list. It
fills in one of those 32-byte records and passes it to `kevent`.

The server never waits on any single client, so one slow client cannot block
the others. If a client does not read its answers, its socket fills up and
`writev` sends only part of an answer, or nothing. The server then notes how
much was sent, stops reading from that client, and asks the kernel to report
when the socket has room again (`client_blocked`). At that point it builds the
same answer again, skips the bytes already sent, and carries on.

### 3. Handling a request (`serve_requests`, `handle_request`)

TCP delivers a stream of bytes, not requests: one `read` may return half a
request, or several at once. So each client has its own buffer, and
`serve_requests` looks in it for the blank line that ends a request. It
answers every complete request in order, and keeps an incomplete one until the
rest arrives.

`handle_request` answers one complete request, which is plain text:

```
GET /flights?from=ZRH&to=JFK HTTP/1.1
Host: 127.0.0.1:8003
...
```

Only the first line matters. The server checks it piece by piece with
`starts_with`, a function that compares text against a known constant and
returns the position just past the match, or 0 if it does not match:

| The text after `GET ` starts with | Goes to |
| --- | --- |
| `/health ` (with the trailing space, so `/healthz` does not match) | `send_health` |
| `/flights?` | `flights` |
| `/directions?` | `directions` |
| anything else | `send_not_found` |

### 4. Checking the query (`parse_query`)

Both `/flights?` and `/directions?` must be followed by exactly
`from=AAA&to=BBB` and then a space. `parse_query` checks each part in turn:
`from=`, three uppercase letters (`skip_code`), `&to=`, three more uppercase
letters, a space. If any part is wrong, the server answers `400`.

Then comes the one trick in this server. The two codes are six letters, and a
register holds eight bytes. So `parse_query` packs both codes into a single
register:

```asm
ldr     w0, [x25]               // 4 bytes at the "from" code: Z R H &
and     x0, x0, #0xffffff       // keep the first 3:           Z R H
ldr     w1, [x26]               // 4 bytes at the "to" code:   J F K (space)
and     x1, x1, #0xffffff       // keep the first 3:           J F K
orr     x0, x0, x1, lsl #24     // combine:                    Z R H J F K
```

The route `ZRH` to `JFK` is now one number. Finding it in the data becomes a
single comparison per entry (`cmp`) instead of comparing text letter by letter.

### 5. The data tables (`gen_data.py`, `build/data.s`)

Parsing CSV and building JSON objects in assembly would be long and
error-prone, so that work is done once, at build time, by `gen_data.py`. It
writes two tables, `flights_table` and `directions_table`. Each entry is 24
bytes:

```asm
.ascii "ZRHJFK"                       // 8 bytes: the route key, as text,
.byte 0, 0                            //          padded with two zero bytes
.quad Lflights_0                      // 8 bytes: where the JSON text is
.quad Lflights_0_end - Lflights_0     // 8 bytes: how long it is
```

followed, further down, by the JSON text itself:

```asm
Lflights_0: .ascii "{\"flight\":\"LX14\",\"airline\":\"Swiss\",\"depart\":\"13:10\",\"arrive\":\"16:05\",\"price_usd\":742}"
```

The first 8 bytes of an entry, read as one number, are exactly what
`parse_query` produces for the same route. That is why a single `cmp` is enough.

### 6. Building the answer

**Directions** (`directions`). The table holds the complete JSON for each
route. The server walks the table until a key matches and sends that entry's
text. If it reaches the end, it answers `404`.

**Flights** (`flights`). A route can have several flights, and the answer
includes how many, so the server walks the table twice:

1. First pass: count the entries whose key matches.
2. Write the opening into the `body` buffer:
   `{"from":"ZRH","to":"JFK","count":3,"flights":[`
3. Second pass: copy each matching entry's JSON into the buffer, with commas
   in between.
4. Write the closing `]}`.

Two small functions do the writing. `append` copies bytes to the buffer and
returns the new end position, so calls can be chained. `append_number` turns a
number into decimal text; it produces the digits last-first by repeatedly
dividing by 10, then copies them out in the right order.

### 7. Sending the answer

**Fixed answers** (`send_fixed`). The health check and the three error answers
never change, so they are stored complete, headers included, as the
`response_...` constants.

**JSON answers** (`send_json`). The `Content-Length` header depends on the
body, so the headers are built in the `headers` buffer using `append` and
`append_number`. The headers and the body are then in two different places in
memory. Rather than copying them together, the server uses `writev`, which
takes a list of (address, length) pairs and sends them as one piece.

Both kinds go through `send_parts`, which also handles an answer that was
only partly sent.

## Memory

The server never asks for memory while running. Everything it needs is
reserved at the end of `server.s`:

| Buffer | Size | Holds |
| --- | ---: | --- |
| `clients` | 1024 × 8 KB | for each client socket: its unanswered request text, and how much of the current answer was sent |
| `headers` | 256 bytes | the response headers being built |
| `body` | 64 KB | the flights response being built |
| `events` | 2 KB | up to 64 ready-socket records from the kernel |
| `change` | 32 bytes | one record, for changing the watch list |
| `parts` | 32 bytes | the two (address, length) pairs for `writev` |

The `clients` records are looked up by socket number. macOS only provides real
memory for the ones that are used. The other buffers are shared by all
clients, which is safe because the server is a single thread and nothing in
them is needed once `writev` returns.

## Limits

These shortcuts keep the code short. They are fine for a benchmark on one
machine and would need fixing for real use:

- **A request can be at most 8 KB.** The connection is closed if it is longer.
- **About 1,000 clients at once.** Further connections are closed right away.
- **Only the `GET ` prefix is checked**, not the rest of the HTTP format.
- **The body buffer has no overflow check at run time.** Instead,
  `gen_data.py` refuses to build if the flights data could exceed it.
- **macOS on Apple Silicon only.** System call numbers, the `kqueue`
  interface and the instruction set are all specific to it.
