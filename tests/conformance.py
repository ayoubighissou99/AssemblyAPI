"""Check that every server returns the expected status and identical bytes.

Usage: python3 tests/conformance.py PORT [PORT ...]

The first port is the reference: its responses are checked against the
expected status and body below, and every other port must match it exactly,
headers included.
"""

import socket
import sys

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
            sock.sendall(f"GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n".encode())
            responses.append(read_response(sock))
    return responses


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

    checked = len(CASES) * len(ports)
    if failures:
        sys.exit(f"{failures} of {checked} checks failed")
    print(f"ok: {checked} responses checked on ports {', '.join(map(str, ports))}")


if __name__ == "__main__":
    main()
