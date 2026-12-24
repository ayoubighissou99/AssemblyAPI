// The API in ARM64 assembly for macOS. Listens on 127.0.0.1:8003.
//
// The server calls the kernel directly and uses no library functions.
// It is a single thread running a kqueue event loop: the kernel reports
// which sockets have data, and each ready socket is served in turn.
//
// Limits, accepted to keep the code short:
//   - a request must fit in REQUEST_MAX bytes, or the connection is closed
//   - at most MAX_CLIENTS sockets, further connections are closed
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
//        (serve_requests: start of the request; also free between requests)
//   x25  pointer to the "from" code      (flights: reused as body pointer when sending)
//   x26  pointer to the "to" code        (flights: reused as body length when sending)
//   x27  route key being looked up
//   x28  number of matching flights

    .equ    SYS_exit,       1
    .equ    SYS_read,       3
    .equ    SYS_close,      6
    .equ    SYS_accept,     30
    .equ    SYS_socket,     97
    .equ    SYS_bind,       104
    .equ    SYS_fcntl,      92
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
    .equ    F_SETFL,        4
    .equ    O_NONBLOCK,     4
    .equ    EAGAIN,         35
    .equ    EVFILT_READ,    -1
    .equ    EVFILT_WRITE,   -2
    .equ    EV_ADD,         0x01
    .equ    EV_DELETE,      0x02
    .equ    EV_ONESHOT,     0x10        // report once, then stop watching

    .equ    KEVENT_SIZE,    32          // size of one struct kevent
    .equ    MAX_EVENTS,     64          // events fetched per kevent call
    .equ    REQUEST_MAX,    8192        // longest request accepted
    .equ    MAX_CLIENTS,    1024        // sockets are numbered below this
    .equ    ENTRY_SIZE,     24          // size of one data table entry, see gen_data.py

// What the server remembers about each client, see `clients` at the end.
    .equ    CLIENT_LENGTH,  0           // bytes waiting in the buffer
    .equ    CLIENT_START,   8           // where the next unanswered request starts
    .equ    CLIENT_NEXT,    16          // where the request after that one starts
    .equ    CLIENT_SENT,    24          // bytes of the current response already sent
    .equ    CLIENT_BUFFER,  32          // the request text, REQUEST_MAX bytes
    .equ    CLIENT_SIZE,    CLIENT_BUFFER + REQUEST_MAX

// What serve_requests and handle_request return.
    .equ    SERVE_DONE,     0           // all answered, wait for more to arrive
    .equ    SERVE_WAIT,     1           // the socket is full, try again later
    .equ    SERVE_FAILED,   2           // close the connection

// Load the address of a symbol into a register.
.macro lea
    adrp    $0, $1@PAGE
    add     $0, $0, $1@PAGEOFF
.endmacro

// Point a register at the record of the client socket in x23. Changes x17.
.macro client_record
    lea     $0, clients
    mov     x17, #CLIENT_SIZE
    madd    $0, x23, x17, $0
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

    // Never wait inside a read or a write: return EAGAIN instead. Accepted
    // sockets inherit this setting from the listener.
    // fcntl(listener, F_SETFL, O_NONBLOCK)
    mov     x0, x19
    mov     x1, #F_SETFL
    mov     x2, #O_NONBLOCK
    mov     x16, #SYS_fcntl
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
    mov     w1, #EVFILT_READ
    mov     w2, #EV_ADD
    bl      watch_socket

// ---------------------------------------------------------------------------
// Event loop: wait for ready sockets, then serve each one.
// ---------------------------------------------------------------------------
event_loop:
    // kevent(kqueue, NULL, 0, events, MAX_EVENTS, NULL) blocks until at
    // least one watched socket is ready and returns how many are.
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
    cmp     x23, #MAX_CLIENTS
    b.hs    close_client                // no room to remember this client

    // Start with an empty record: the socket number may have been used before.
    client_record x9
    stp     xzr, xzr, [x9]              // CLIENT_LENGTH, CLIENT_START
    stp     xzr, xzr, [x9, #16]         // CLIENT_NEXT, CLIENT_SENT

    // Writing to a socket the client already closed must return an error
    // instead of killing the process with SIGPIPE.
    // setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
    mov     x0, x23
    mov     x1, #SOL_SOCKET
    mov     x2, #SO_NOSIGPIPE
    lea     x3, one
    mov     x4, #4
    mov     x16, #SYS_setsockopt
    svc     #0x80

watch_client:
    mov     x0, x23
    mov     w1, #EVFILT_READ
    mov     w2, #EV_ADD
    bl      watch_socket
    b       next_event

client_ready:
    ldrsh   w9, [x22, #8 - KEVENT_SIZE] // second field of the event: the filter
    cmp     w9, #EVFILT_WRITE
    b.eq    client_writable

    // Add what arrived to the end of the client's buffer. There is always
    // room, because serve_requests never leaves the buffer full.
    // read(client, buffer + length, REQUEST_MAX - length)
    client_record x24
    ldr     x9, [x24, #CLIENT_LENGTH]
    mov     x0, x23
    add     x1, x24, #CLIENT_BUFFER
    add     x1, x1, x9
    mov     x2, #REQUEST_MAX
    sub     x2, x2, x9
    mov     x16, #SYS_read
    svc     #0x80
    b.cs    1f
    cbz     x0, close_client            // 0 bytes: the client closed the connection
    ldr     x9, [x24, #CLIENT_LENGTH]
    add     x9, x9, x0
    str     x9, [x24, #CLIENT_LENGTH]
    bl      serve_requests
    cmp     x0, #SERVE_WAIT
    b.eq    client_blocked
    b.hi    close_client
    b       next_event
1:  cmp     x0, #EAGAIN                 // nothing to read after all
    b.eq    next_event
    b       close_client

client_blocked:
    // The client is not reading its responses, so its socket is full. Stop
    // reading its requests and continue once the socket has room again.
    mov     x0, x23
    mov     w1, #EVFILT_READ
    mov     w2, #EV_DELETE
    bl      watch_socket
wait_writable:
    mov     x0, x23
    mov     w1, #EVFILT_WRITE
    mov     w2, #(EV_ADD | EV_ONESHOT)
    bl      watch_socket
    b       next_event

client_writable:
    // Room again: finish the interrupted response and any requests after it,
    // then go back to reading.
    bl      serve_requests
    cmp     x0, #SERVE_WAIT
    b.eq    wait_writable
    b.hi    close_client
    b       watch_client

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
// watch_socket: change how the kqueue watches socket x0.
// w1 = which events (EVFILT_...), w2 = what to do (EV_...).
// ---------------------------------------------------------------------------
watch_socket:
    // Fill in a struct kevent: { ident, filter, flags, fflags, data, udata }
    lea     x9, change
    str     x0, [x9]                    // ident  = the socket
    strh    w1, [x9, #8]                // filter = readable or writable
    strh    w2, [x9, #10]               // flags  = add or delete
    str     wzr, [x9, #12]
    str     xzr, [x9, #16]
    str     xzr, [x9, #24]
    // kevent(kqueue, &change, 1, NULL, 0, NULL)
    mov     x0, x20
    mov     x1, x9
    mov     x2, #1
    mov     x3, #0
    mov     x4, #0
    mov     x5, #0
    mov     x16, #SYS_kevent
    svc     #0x80
    ret

// ---------------------------------------------------------------------------
// serve_requests: answer every complete request in the client's buffer.
// Returns SERVE_DONE, SERVE_WAIT or SERVE_FAILED in x0.
// ---------------------------------------------------------------------------
serve_requests:
    stp     x29, x30, [sp, #-16]!

next_request:
    client_record x9
    ldp     x10, x11, [x9]              // CLIENT_LENGTH, CLIENT_START
    add     x12, x9, #CLIENT_BUFFER     // x12 = start of the buffer
    add     x24, x12, x11               // x24 = start of the request
    add     x13, x12, x10               // x13 = end of the text received so far

    // A request is complete once the blank line after its headers is there:
    // look for the four bytes "\r\n\r\n", with x14 just past them.
    mov     w15, #0x0a0d                // "\r\n" as a number, low byte first
    movk    w15, #0x0a0d, lsl #16
    add     x14, x24, #4
1:  cmp     x14, x13
    b.hi    request_incomplete
    ldur    w16, [x14, #-4]
    cmp     w16, w15
    b.eq    2f
    add     x14, x14, #1
    b       1b

2:  sub     x14, x14, x12
    str     x14, [x9, #CLIENT_NEXT]
    bl      handle_request
    cbnz    x0, serve_return            // SERVE_WAIT or SERVE_FAILED

    // Sent in full: move on to the next request.
    client_record x9
    ldr     x10, [x9, #CLIENT_NEXT]
    str     x10, [x9, #CLIENT_START]
    str     xzr, [x9, #CLIENT_SENT]
    b       next_request

request_incomplete:
    // Move the incomplete request, if any, to the front of the buffer to
    // make room for the rest of it.
    sub     x2, x10, x11
    str     x2, [x9, #CLIENT_LENGTH]
    str     xzr, [x9, #CLIENT_START]
    mov     x0, #SERVE_FAILED
    cmp     x2, #REQUEST_MAX            // the buffer is full: request too long
    b.eq    serve_return
    cbz     x11, 3f                     // already at the front
    mov     x0, x12
    mov     x1, x24
    bl      append
3:  mov     x0, #SERVE_DONE

serve_return:
    ldp     x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
// handle_request: answer the complete request at x24.
// Returns SERVE_DONE, SERVE_WAIT or SERVE_FAILED in x0. After SERVE_WAIT,
// calling it again for the same request sends the rest of the response.
//
// The end of the request needs no check: matching stops at the blank line at
// the latest, because no constant contains a line break.
// ---------------------------------------------------------------------------
handle_request:
    stp     x29, x30, [sp, #-16]!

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
    lea     x4, parts
    stp     x1, x2, [x4]
    stp     x1, xzr, [x4, #16]          // no second part
    b       send_parts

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
    // fall through

// Send the response described by the two entries at x4 = parts.
send_parts:
    // If an earlier attempt sent some of this response, skip those bytes:
    // first from the first part, then from the second.
    client_record x24
    ldr     x9, [x24, #CLIENT_SENT]
    ldp     x5, x6, [x4]
    ldp     x7, x8, [x4, #16]
    cmp     x9, x6
    csel    x10, x9, x6, lo             // x10 = bytes to skip in the first part
    add     x5, x5, x10
    sub     x6, x6, x10
    sub     x9, x9, x10                 // x9  = bytes to skip in the second part
    add     x7, x7, x9
    sub     x8, x8, x9
    stp     x5, x6, [x4]
    stp     x7, x8, [x4, #16]
    add     x26, x6, x8                 // x26 = bytes left to send

    // writev(client, parts, 2)
    mov     x0, x23
    mov     x1, x4
    mov     x2, #2
    mov     x16, #SYS_writev
    svc     #0x80
    b.cs    1f
    ldr     x9, [x24, #CLIENT_SENT]
    add     x9, x9, x0
    str     x9, [x24, #CLIENT_SENT]
    cmp     x0, x26
    mov     x0, #SERVE_DONE
    b.eq    request_done
    mov     x0, #SERVE_WAIT             // only part of it fitted
    b       request_done
1:  cmp     x0, #EAGAIN
    mov     x0, #SERVE_WAIT             // none of it fitted
    b.eq    request_done
    mov     x0, #SERVE_FAILED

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
    .zerofill __DATA,__bss,clients,CLIENT_SIZE*MAX_CLIENTS,3 // one record per client socket
    .zerofill __DATA,__bss,headers,256,3                    // response headers being built
    .zerofill __DATA,__bss,body,65536,3                     // response body being built
    .zerofill __DATA,__bss,parts,32,3                       // (address, length) pairs for writev
