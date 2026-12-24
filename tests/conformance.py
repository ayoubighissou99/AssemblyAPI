"""Check that every server returns the expected status and identical bytes.

Usage: python3 tests/conformance.py PORT [PORT ...]

The first port is the reference: its responses are checked against the
expected status and body below, and every other port must match it exactly,
headers included.

Each server is also checked for how it treats the connection itself: several
requests arriving at once, a request arriving in pieces, and a client that
does not read its responses.
"""

import socket
import sys
import threading
import time

# (request target, expected status, text the body must contain)
CASES = [
    ("/health", 200, '{"status":"ok"}'),
    ("/flights?from=ZRH&to=JFK", 200, '"count":3,"flights":[{"flight":"LX14","airline":"Swiss"'),
    ("/flights?from=JFK&to=LHR", 200, '"airline":"American Airlines","depart":"18:10","arrive":"06:20","price_usd":640}]}'),
    ("/flights?from=CMN&to=JFK", 200, '"count":1,'),
    ("/flights?from=AAA&to=BBB", 200, '{"from":"AAA","to":"BBB","count":0,"flights":[]}'),
    ("/flights?from=zrh&to=JFK", 400, '{"error":"expected ?from=AAA&to=BBB"}'),
    ("/flights?to=JFK&from=ZRH", 400, "expected"),
    ("/flights?from=ZRH&to=JFKX", 400, "expected"),
    ("/flights?from=ZRH", 400, "expected"),
    ("/flights?", 400, "expected"),
    ("/flights", 404, '{"error":"not found"}'),
    ("/directions?from=ZRH&to=GVA", 200, '{"from":"ZRH","to":"GVA","distance_km":278,"duration_min":170,"steps":["Take A1 west toward Bern",'),
    ("/directions?from=LHR&to=LGW", 200, '"Arrive at Gatwick"]}'),
    ("/directions?from=ZRH&to=JFK", 404, '{"error":"route not found"}'),
    ("/directions?from=ZRH&to=", 400, "expected"),
    ("/directions", 404, '{"error":"not found"}'),
    ("/", 404, '{"error":"not found"}'),
    ("/healthz", 404, '{"error":"not found"}'),
]


def read_response(sock):
    """Read one response from a keep-alive connection, using Content-Length."""
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = sock.recv(65536)
        if not chunk:
            raise ConnectionError("server closed the connection")
        data += chunk
    head, _, body = data.partition(b"\r\n\r\n")
    length = None
    for line in head.split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        if name.lower() == b"content-length":
            length = int(value)
    if length is None:
        raise ValueError("response has no Content-Length")
    while len(body) < length:
        chunk = sock.recv(65536)
        if not chunk:
            raise ConnectionError("server closed the connection mid-body")
        body += chunk
    return head + b"\r\n\r\n" + body


def fetch_all(port):
    """Send every case over a single connection, which also tests keep-alive."""
    responses = []
    with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
        for target, _, _ in CASES:
            sock.sendall(request(target))
            responses.append(read_response(sock))
    return responses


def request(target):
    return f"GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n".encode()


def read_exactly(sock, size):
    data = bytearray()
    while len(data) < size:
        chunk = sock.recv(65536)
        if not chunk:
            raise ConnectionError(f"server closed the connection after {len(data)} of {size} bytes")
        data += chunk
    return bytes(data)


def check_pipelined(port, responses):
    """Every request that arrives in one packet gets its response, in order."""
    with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
        sock.sendall(b"".join(request(target) for target, _, _ in CASES))
        expected = b"".join(responses)
        assert read_exactly(sock, len(expected)) == expected, "wrong responses"


def check_split(port, responses):
    """A request may arrive in pieces, cut at any point."""
    target = "/flights?from=ZRH&to=JFK"
    expected = responses[[case[0] for case in CASES].index(target)]
    data = request(target)
    with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        for cut in range(1, len(data)):
            sock.sendall(data[:cut])
            time.sleep(0.002)  # let the server read the first piece on its own
            sock.sendall(data[cut:])
            assert read_exactly(sock, len(expected)) == expected, f"wrong response, cut at byte {cut}"


def check_slow_client(port, responses):
    """A client that does not read must not block others or lose any response."""
    target = "/flights?from=ZRH&to=JFK"
    expected = responses[[case[0] for case in CASES].index(target)]
    count = 40000  # more requests and responses than the socket buffers hold

    def send():
        try:
            slow.sendall(request(target) * count)
        except OSError:
            pass  # the reading side reports the failure

    with socket.socket() as slow:
        # Small buffers on this side, so that they fill up quickly.
        slow.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
        slow.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
        slow.settimeout(10)
        slow.connect(("127.0.0.1", port))
        sender = threading.Thread(target=send, daemon=True)
        sender.start()
        time.sleep(0.5)  # long enough for the unread responses to fill the buffers
        assert sender.is_alive(), "took every request without waiting for its responses to be read"

        with socket.create_connection(("127.0.0.1", port), timeout=2) as other:
            other.sendall(request("/health"))
            assert read_response(other) == responses[0], "wrong response to another client"

        # Once the slow client starts reading, every response is there.
        assert read_exactly(slow, len(expected) * count) == expected * count, "wrong responses"
        sender.join()


CONNECTION_CHECKS = [
    ("several requests at once", check_pipelined),
    ("request in pieces", check_split),
    ("client that does not read", check_slow_client),
]


def main():
    ports = [int(arg) for arg in sys.argv[1:]]
    if not ports:
        sys.exit(__doc__)

    failures = 0
    reference = fetch_all(ports[0])
    for (target, status, fragment), response in zip(CASES, reference):
        got_status = int(response.split(b" ", 2)[1])
        body = response.partition(b"\r\n\r\n")[2].decode()
        if got_status != status or fragment not in body:
            failures += 1
            print(f"FAIL port {ports[0]} {target}: expected {status} containing {fragment!r}")
            print(f"     got {got_status}: {body}")

    for port in ports[1:]:
        for (target, _, _), expected, response in zip(CASES, reference, fetch_all(port)):
            if response != expected:
                failures += 1
                print(f"FAIL port {port} {target}: differs from port {ports[0]}")
                print(f"     expected {expected!r}")
                print(f"     got      {response!r}")

    for port in ports:
        for name, check in CONNECTION_CHECKS:
            try:
                check(port, reference)
            except (AssertionError, OSError) as error:
                failures += 1
                print(f"FAIL port {port} {name}: {error or type(error).__name__}")

    checked = (len(CASES) + len(CONNECTION_CHECKS)) * len(ports)
    if failures:
        sys.exit(f"{failures} of {checked} checks failed")
    print(f"ok: {checked} checks passed on ports {', '.join(map(str, ports))}")


if __name__ == "__main__":
    main()
