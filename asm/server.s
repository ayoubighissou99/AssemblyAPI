// The API in ARM64 assembly for macOS. Listens on 127.0.0.1:8003.
//
// The server calls the kernel directly and uses no library functions.
// It is a single thread running a kqueue event loop: the kernel reports
// which sockets have data, and each ready socket is served in turn.
//
// Limits, accepted to keep the code short:
//   - a request must arrive in a single read (true for these small GETs)
//   - the response is sent with a single write, with no retry if the
//     socket buffer is full
//   - the request method is not checked beyond the "GET " prefix
//
// How a system call works here: the call number goes in x16, arguments in
// x0-x5, then `svc #0x80` enters the kernel. The result comes back in x0.
// On failure the carry flag is set, which `b.cs` tests.
//
// Registers that hold state across the whole program:
//   x19  listening socket
//   x20  kqueue
//   x21  events left to process in the current batch
//   x22  pointer to the next event in the batch
//   x23  client socket being served
// Used while handling one request:
//   x24  read position in the request text
//   x25  pointer to the "from" code      (flights: reused as body pointer when sending)
//   x26  pointer to the "to" code        (flights: reused as body length when sending)
//   x27  route key being looked up
//   x28  number of matching flights

    .equ    SYS_exit,       1
    .equ    SYS_read,       3
    .equ    SYS_write,      4
    .equ    SYS_close,      6
    .equ    SYS_accept,     30
    .equ    SYS_socket,     97
    .equ    SYS_bind,       104
    .equ    SYS_setsockopt, 105
    .equ    SYS_listen,     106
    .equ    SYS_writev,     121
    .equ    SYS_kqueue,     362
    .equ    SYS_kevent,     363

    .equ    AF_INET,        2
    .equ    SOCK_STREAM,    1
    .equ    SOL_SOCKET,     0xffff
    .equ    SO_REUSEADDR,   0x0004
    .equ    SO_NOSIGPIPE,   0x1022
    .equ    EVFILT_READ,    -1
    .equ    EV_ADD,         1

    .equ    KEVENT_SIZE,    32          // size of one struct kevent
    .equ    MAX_EVENTS,     64          // events fetched per kevent call
    .equ    REQUEST_MAX,    4096
    .equ    ENTRY_SIZE,     24          // size of one data table entry, see gen_data.py

// Load the address of a symbol into a register.
.macro lea
    adrp    $0, $1@PAGE
    add     $0, $0, $1@PAGEOFF
.endmacro

// Append a text constant to the output at x0. `name_len` must be defined.
.macro append_const
    lea     x1, $0
    mov     x2, #$0_len
    bl      append
.endmacro

    .text
    .globl  _main
    .p2align 2

// ---------------------------------------------------------------------------
// Startup: create the listening socket and the kqueue.
// ---------------------------------------------------------------------------
_main:
    // socket(AF_INET, SOCK_STREAM, 0)
    mov     x0, #AF_INET
    mov     x1, #SOCK_STREAM
    mov     x2, #0
    mov     x16, #SYS_socket
    svc     #0x80
    b.cs    fatal
    mov     x19, x0

    // Allow restarting the server while old connections linger.
    // setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, 4)
    mov     x0, x19
    mov     x1, #SOL_SOCKET
    mov     x2, #SO_REUSEADDR
    lea     x3, one
    mov     x4, #4
    mov     x16, #SYS_setsockopt
    svc     #0x80

    // bind(listener, &listen_address, 16)
    mov     x0, x19
    lea     x1, listen_address
    mov     x2, #16
    mov     x16, #SYS_bind
    svc     #0x80
    b.cs    fatal

    // listen(listener, 128)
    mov     x0, x19
    mov     x1, #128
    mov     x16, #SYS_listen
    svc     #0x80
    b.cs    fatal

    // kqueue()
    mov     x16, #SYS_kqueue
    svc     #0x80
    b.cs    fatal
    mov     x20, x0

    // Ask to be told when the listener has a connection waiting.
    mov     x0, x19
    bl      watch_socket

// ---------------------------------------------------------------------------
// Event loop: wait for ready sockets, then serve each one.
// ---------------------------------------------------------------------------
event_loop:
    // kevent(kqueue, NULL, 0, events, MAX_EVENTS, NULL) blocks until at
    // least one watched socket is readable and returns how many are.
    mov     x0, x20
    mov     x1, #0
    mov     x2, #0
    lea     x3, events
    mov     x4, #MAX_EVENTS
    mov     x5, #0
    mov     x16, #SYS_kevent
    svc     #0x80
    b.cs    event_loop
    mov     x21, x0
    lea     x22, events

next_event:
    cbz     x21, event_loop
    ldr     x23, [x22]                  // first field of the event: the socket
    add     x22, x22, #KEVENT_SIZE
    sub     x21, x21, #1
    cmp     x23, x19
    b.ne    client_ready

    // The listener is readable: a new connection is waiting.
    // accept(listener, NULL, NULL)
    mov     x0, x19
    mov     x1, #0
    mov     x2, #0
    mov     x16, #SYS_accept
    svc     #0x80
    b.cs    next_event
    mov     x23, x0

    // Writing to a socket the client already closed must return an error
    // instead of killing the process with SIGPIPE.
    // setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
    mov     x1, #SOL_SOCKET
    mov     x2, #SO_NOSIGPIPE
    lea     x3, one
    mov     x4, #4
    mov     x16, #SYS_setsockopt
    svc     #0x80

    mov     x0, x23
    bl      watch_socket
    b       next_event

client_ready:
    // read(client, request, REQUEST_MAX)
    mov     x0, x23
    lea     x1, request
    mov     x2, #REQUEST_MAX
    mov     x16, #SYS_read
    svc     #0x80
    b.cs    close_client
    cbz     x0, close_client            // 0 bytes: the client closed the connection
    bl      handle_request
    b       next_event

close_client:
    // Closing a socket also removes it from the kqueue.
    mov     x0, x23
    mov     x16, #SYS_close
    svc     #0x80
    b       next_event

fatal:
    mov     x0, #1
    mov     x16, #SYS_exit
    svc     #0x80

// ---------------------------------------------------------------------------
// watch_socket: register socket x0 with the kqueue for "readable" events.
// ---------------------------------------------------------------------------
watch_socket:
    // Fill in a struct kevent: { ident, filter, flags, fflags, data, udata }
    lea     x1, change
    str     x0, [x1]                    // ident  = the socket
    mov     w2, #EVFILT_READ
    strh    w2, [x1, #8]                // filter = readable
    mov     w2, #EV_ADD
    strh    w2, [x1, #10]               // flags  = add to the queue
    str     wzr, [x1, #12]
    str     xzr, [x1, #16]
    str     xzr, [x1, #24]
    // kevent(kqueue, &change, 1, NULL, 0, NULL)
    mov     x0, x20
    mov     x2, #1
    mov     x3, #0
    mov     x4, #0
    mov     x5, #0
    mov     x16, #SYS_kevent
    svc     #0x80
    ret

// ---------------------------------------------------------------------------
// handle_request: answer the request of x0 bytes sitting in `request`.
// ---------------------------------------------------------------------------
handle_request:
    stp     x29, x30, [sp, #-16]!
    lea     x24, request
    strb    wzr, [x24, x0]              // end marker, so stale bytes are never matched

    mov     x0, x24
    lea     x1, text_get
    mov     x2, #text_get_len
    bl      starts_with
    cbz     x0, send_not_found
    mov     x24, x0                     // x24 = the request target, e.g. "/health HTTP/1.1"

    // The trailing space in "/health " makes this an exact match.
    lea     x1, text_health
    mov     x2, #text_health_len
    bl      starts_with
    cbnz    x0, send_health

    mov     x0, x24
    lea     x1, text_flights
    mov     x2, #text_flights_len
    bl      starts_with
    cbnz    x0, flights

    mov     x0, x24
    lea     x1, text_directions
    mov     x2, #text_directions_len
    bl      starts_with
    cbnz    x0, directions

send_not_found:
    lea     x1, response_not_found
    mov     x2, #response_not_found_len
    b       send_fixed

send_health:
    lea     x1, response_health
    mov     x2, #response_health_len
    b       send_fixed

send_bad_query:
    lea     x1, response_bad_query
    mov     x2, #response_bad_query_len
    b       send_fixed

send_no_route:
    lea     x1, response_no_route
    mov     x2, #response_no_route_len

// Send a complete, prepared response: x1 = address, x2 = length.
send_fixed:
    mov     x0, x23
    mov     x16, #SYS_write
    svc     #0x80
    b       request_done

// GET /directions?from=AAA&to=BBB    (x0 points just past the "?")
directions:
    bl      parse_query
    cbz     x0, send_bad_query
    lea     x9, directions_table
    lea     x10, directions_end
1:  cmp     x9, x10
    b.eq    send_no_route
    ldr     x11, [x9]                   // entry key
    cmp     x11, x0
    b.eq    2f
    add     x9, x9, #ENTRY_SIZE
    b       1b
2:  ldp     x1, x2, [x9, #8]            // the entry's JSON address and length
    b       send_json

// GET /flights?from=AAA&to=BBB       (x0 points just past the "?")
flights:
    bl      parse_query
    cbz     x0, send_bad_query
    mov     x27, x0

    // First pass over the table: count the matching flights.
    lea     x9, flights_table
    lea     x10, flights_end
    mov     x28, #0
1:  cmp     x9, x10
    b.eq    2f
    ldr     x11, [x9], #ENTRY_SIZE
    cmp     x11, x27
    cinc    x28, x28, eq
    b       1b
2:
    // {"from":"AAA","to":"BBB","count":N,"flights":[
    lea     x0, body
    append_const json_from
    mov     x1, x25
    mov     x2, #3
    bl      append
    append_const json_to
    mov     x1, x26
    mov     x2, #3
    bl      append
    append_const json_count
    mov     x1, x28
    bl      append_number
    append_const json_flights

    // Second pass: copy each matching flight, separated by commas.
    lea     x9, flights_table
    mov     x12, #0                     // flights written so far
3:  cmp     x9, x10
    b.eq    6f
    ldr     x11, [x9]
    cmp     x11, x27
    b.ne    5f
    cbz     x12, 4f
    mov     w3, #','
    strb    w3, [x0], #1
4:  ldp     x1, x2, [x9, #8]
    bl      append
    add     x12, x12, #1
5:  add     x9, x9, #ENTRY_SIZE
    b       3b
6:
    append_const json_end
    lea     x1, body
    sub     x2, x0, x1
    // fall through

// Send "200 OK" with a JSON body: x1 = address, x2 = length.
send_json:
    mov     x25, x1
    mov     x26, x2

    // Build the headers, which depend on the body length.
    lea     x0, headers
    append_const header_start
    mov     x1, x26
    bl      append_number
    append_const header_end

    // writev sends the headers and the body in one call, without first
    // copying them into one buffer. It takes a list of (address, length).
    lea     x4, parts
    lea     x5, headers
    sub     x6, x0, x5
    stp     x5, x6, [x4]
    stp     x25, x26, [x4, #16]
    // writev(client, parts, 2)
    mov     x0, x23
    mov     x1, x4
    mov     x2, #2
    mov     x16, #SYS_writev
    svc     #0x80

request_done:
    ldp     x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
// parse_query: check that x0 points at exactly "from=AAA&to=BBB ".
// Returns the route key in x0 (the six letters packed into one register,
// matching the keys in the data tables), or 0 if the query is malformed.
// Sets x25 and x26 to the two codes.
// ---------------------------------------------------------------------------
parse_query:
    stp     x29, x30, [sp, #-16]!
    lea     x1, text_from
    mov     x2, #text_from_len
    bl      starts_with
    cbz     x0, 1f
    mov     x25, x0
    bl      skip_code
    cbz     x0, 1f
    lea     x1, text_to
    mov     x2, #text_to_len
    bl      starts_with
    cbz     x0, 1f
    mov     x26, x0
    bl      skip_code
    cbz     x0, 1f
    ldrb    w1, [x0]
    cmp     w1, #' '                    // the target must end right after the code
    b.ne    1f

    ldr     w0, [x25]                   // loads 4 bytes: the code and one extra
    and     x0, x0, #0xffffff           // keep the 3 code bytes
    ldr     w1, [x26]
    and     x1, x1, #0xffffff
    orr     x0, x0, x1, lsl #24
    ldp     x29, x30, [sp], #16
    ret
1:  mov     x0, #0
    ldp     x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
// skip_code: x0 must point at three letters A-Z.
// Returns x0 just past them, or 0 if they are not all uppercase letters.
// ---------------------------------------------------------------------------
skip_code:
    mov     x2, #3
1:  ldrb    w3, [x0], #1
    sub     w3, w3, #'A'
    cmp     w3, #25                     // unsigned: anything outside A-Z is "higher"
    b.hi    2f
    subs    x2, x2, #1
    b.ne    1b
    ret
2:  mov     x0, #0
    ret

// ---------------------------------------------------------------------------
// starts_with: does the text at x0 begin with the x2 bytes at x1?
// Returns x0 just past the match, or 0 if it does not match.
// ---------------------------------------------------------------------------
starts_with:
1:  ldrb    w3, [x0], #1
    ldrb    w4, [x1], #1
    cmp     w3, w4
    b.ne    2f
    subs    x2, x2, #1
    b.ne    1b
    ret
2:  mov     x0, #0
    ret

// ---------------------------------------------------------------------------
// append: copy x2 bytes from x1 to x0. Returns x0 just past the copy.
// Changes only x1-x3.
// ---------------------------------------------------------------------------
append:
    cbz     x2, 2f
1:  ldrb    w3, [x1], #1
    strb    w3, [x0], #1
    subs    x2, x2, #1
    b.ne    1b
2:  ret

// ---------------------------------------------------------------------------
// append_number: write x1 as decimal text at x0. Returns x0 just past it.
// Changes only x1-x5.
// ---------------------------------------------------------------------------
append_number:
    sub     sp, sp, #32
    add     x2, sp, #32                 // digits are produced last-first,
    mov     x3, #10                     // so fill a scratch area backwards
1:  udiv    x4, x1, x3
    msub    x5, x4, x3, x1              // x5 = x1 % 10
    add     w5, w5, #'0'
    strb    w5, [x2, #-1]!
    mov     x1, x4
    cbnz    x1, 1b
    add     x3, sp, #32
2:  ldrb    w5, [x2], #1                // then copy them out in order
    strb    w5, [x0], #1
    cmp     x2, x3
    b.ne    2b
    add     sp, sp, #32
    ret

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------
    .section __TEXT,__const

// struct sockaddr_in for 127.0.0.1:8003. The port is stored high byte first.
listen_address:
    .byte   16, AF_INET
    .byte   8003 >> 8, 8003 & 0xff
    .byte   127, 0, 0, 1
    .quad   0

    .p2align 2
one:
    .long   1

text_get:           .ascii "GET "
    .equ text_get_len, . - text_get
text_health:        .ascii "/health "
    .equ text_health_len, . - text_health
text_flights:       .ascii "/flights?"
    .equ text_flights_len, . - text_flights
text_directions:    .ascii "/directions?"
    .equ text_directions_len, . - text_directions
text_from:          .ascii "from="
    .equ text_from_len, . - text_from
text_to:            .ascii "&to="
    .equ text_to_len, . - text_to

json_from:          .ascii "{\"from\":\""
    .equ json_from_len, . - json_from
json_to:            .ascii "\",\"to\":\""
    .equ json_to_len, . - json_to
json_count:         .ascii "\",\"count\":"
    .equ json_count_len, . - json_count
json_flights:       .ascii ",\"flights\":["
    .equ json_flights_len, . - json_flights
json_end:           .ascii "]}"
    .equ json_end_len, . - json_end

header_start:
    .ascii "HTTP/1.1 200 OK\r\n"
    .ascii "Content-Type: application/json\r\n"
    .ascii "Content-Length: "
    .equ header_start_len, . - header_start
header_end:
    .ascii "\r\n"
    .ascii "Connection: keep-alive\r\n"
    .ascii "\r\n"
    .equ header_end_len, . - header_end

// Responses that never change are stored complete, headers included.
response_health:
    .ascii "HTTP/1.1 200 OK\r\n"
    .ascii "Content-Type: application/json\r\n"
    .ascii "Content-Length: 15\r\n"
    .ascii "Connection: keep-alive\r\n"
    .ascii "\r\n"
    .ascii "{\"status\":\"ok\"}"
    .equ response_health_len, . - response_health

response_bad_query:
    .ascii "HTTP/1.1 400 Bad Request\r\n"
    .ascii "Content-Type: application/json\r\n"
    .ascii "Content-Length: 37\r\n"
    .ascii "Connection: keep-alive\r\n"
    .ascii "\r\n"
    .ascii "{\"error\":\"expected ?from=AAA&to=BBB\"}"
    .equ response_bad_query_len, . - response_bad_query

response_not_found:
    .ascii "HTTP/1.1 404 Not Found\r\n"
    .ascii "Content-Type: application/json\r\n"
    .ascii "Content-Length: 21\r\n"
    .ascii "Connection: keep-alive\r\n"
    .ascii "\r\n"
    .ascii "{\"error\":\"not found\"}"
    .equ response_not_found_len, . - response_not_found

response_no_route:
    .ascii "HTTP/1.1 404 Not Found\r\n"
    .ascii "Content-Type: application/json\r\n"
    .ascii "Content-Length: 27\r\n"
    .ascii "Connection: keep-alive\r\n"
    .ascii "\r\n"
    .ascii "{\"error\":\"route not found\"}"
    .equ response_no_route_len, . - response_no_route

// ---------------------------------------------------------------------------
// Working memory, zero-filled at startup: name, size in bytes, alignment (2^n)
// ---------------------------------------------------------------------------
    .zerofill __DATA,__bss,change,KEVENT_SIZE,3             // one struct kevent to register
    .zerofill __DATA,__bss,events,KEVENT_SIZE*MAX_EVENTS,3  // events returned by the kernel
    .zerofill __DATA,__bss,request,REQUEST_MAX+16,3         // incoming request text
    .zerofill __DATA,__bss,headers,256,3                    // response headers being built
    .zerofill __DATA,__bss,body,65536,3                     // response body being built
    .zerofill __DATA,__bss,parts,32,3                       // (address, length) pairs for writev
