"""The API in Python, using only the standard library. Listens on 127.0.0.1:8001."""

import json
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT = 8001
DATA = Path(__file__).resolve().parent.parent / "data"
QUERY = re.compile(r"from=([A-Z]{3})&to=([A-Z]{3})")


def to_json(value):
    return json.dumps(value, separators=(",", ":")).encode()


def load_flights():
    flights = {}
    for line in (DATA / "flights.csv").read_text().splitlines():
        src, dst, flight, airline, depart, arrive, price = line.split(";")
        flights.setdefault((src, dst), []).append(
            {
                "flight": flight,
                "airline": airline,
                "depart": depart,
                "arrive": arrive,
                "price_usd": int(price),
            }
        )
    return flights


def load_directions():
    directions = {}
    for line in (DATA / "directions.csv").read_text().splitlines():
        src, dst, distance, duration, steps = line.split(";")
        directions[(src, dst)] = {
            "from": src,
            "to": dst,
            "distance_km": int(distance),
            "duration_min": int(duration),
            "steps": steps.split("|"),
        }
    return directions


FLIGHTS = load_flights()
DIRECTIONS = load_directions()

HEALTH = 200, to_json({"status": "ok"})
BAD_QUERY = 400, to_json({"error": "expected ?from=AAA&to=BBB"})
NOT_FOUND = 404, to_json({"error": "not found"})
NO_ROUTE = 404, to_json({"error": "route not found"})


def route(target):
    """Map a request target such as '/flights?from=ZRH&to=JFK' to (status, body)."""
    if target == "/health":
        return HEALTH

    if target.startswith("/flights?"):
        query = QUERY.fullmatch(target[len("/flights?"):])
        if not query:
            return BAD_QUERY
        src, dst = query.groups()
        found = FLIGHTS.get((src, dst), [])
        return 200, to_json(
            {"from": src, "to": dst, "count": len(found), "flights": found}
        )

    if target.startswith("/directions?"):
        query = QUERY.fullmatch(target[len("/directions?"):])
        if not query:
            return BAD_QUERY
        found = DIRECTIONS.get(query.groups())
        return (200, to_json(found)) if found else NO_ROUTE

    return NOT_FOUND


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # Buffer the response so headers and body leave in a single packet.
    wbufsize = -1

    def do_GET(self):
        status, body = route(self.path)
        # send_response_only skips the Server and Date headers, which the
        # other two implementations do not send.
        self.send_response_only(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer.request_queue_size = 128
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"python server listening on http://127.0.0.1:{PORT}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
