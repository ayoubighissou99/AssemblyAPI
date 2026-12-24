//! The API in Rust, using only the standard library. Listens on 127.0.0.1:8002.

use std::collections::HashMap;
use std::fmt::Write as _;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::thread;

const PORT: u16 = 8002;
const MAX_REQUEST_BYTES: usize = 8192;

// The data is compiled into the binary.
const FLIGHTS_CSV: &str = include_str!("../../data/flights.csv");
const DIRECTIONS_CSV: &str = include_str!("../../data/directions.csv");

const HEALTH: &str = r#"{"status":"ok"}"#;
const BAD_QUERY: &str = r#"{"error":"expected ?from=AAA&to=BBB"}"#;
const NOT_FOUND: &str = r#"{"error":"not found"}"#;
const NO_ROUTE: &str = r#"{"error":"route not found"}"#;

type Route<'a> = (&'a str, &'a str);

struct Flight {
    flight: &'static str,
    airline: &'static str,
    depart: &'static str,
    arrive: &'static str,
    price_usd: u32,
}

struct Directions {
    distance_km: u32,
    duration_min: u32,
    steps: Vec<&'static str>,
}

struct Api {
    flights: HashMap<Route<'static>, Vec<Flight>>,
    directions: HashMap<Route<'static>, Directions>,
}

impl Api {
    fn load() -> Api {
        let mut flights: HashMap<Route, Vec<Flight>> = HashMap::new();
        for line in FLIGHTS_CSV.lines() {
            let f: Vec<&str> = line.split(';').collect();
            flights.entry((f[0], f[1])).or_default().push(Flight {
                flight: f[2],
                airline: f[3],
                depart: f[4],
                arrive: f[5],
                price_usd: f[6].parse().expect("price_usd must be a number"),
            });
        }

        let mut directions = HashMap::new();
        for line in DIRECTIONS_CSV.lines() {
            let f: Vec<&str> = line.split(';').collect();
            directions.insert(
                (f[0], f[1]),
                Directions {
                    distance_km: f[2].parse().expect("distance_km must be a number"),
                    duration_min: f[3].parse().expect("duration_min must be a number"),
                    steps: f[4].split('|').collect(),
                },
            );
        }

        Api { flights, directions }
    }

    /// Map a request target such as `/flights?from=ZRH&to=JFK` to (status, body).
    fn route(&self, target: &str) -> (&'static str, String) {
        if target == "/health" {
            return ("200 OK", HEALTH.to_string());
        }

        if let Some(query) = target.strip_prefix("/flights?") {
            let Some((src, dst)) = parse_query(query) else {
                return ("400 Bad Request", BAD_QUERY.to_string());
            };
            let found = self.flights.get(&(src, dst)).map_or(&[][..], Vec::as_slice);
            return ("200 OK", flights_json(src, dst, found));
        }

        if let Some(query) = target.strip_prefix("/directions?") {
            let Some((src, dst)) = parse_query(query) else {
                return ("400 Bad Request", BAD_QUERY.to_string());
            };
            return match self.directions.get(&(src, dst)) {
                Some(found) => ("200 OK", directions_json(src, dst, found)),
                None => ("404 Not Found", NO_ROUTE.to_string()),
            };
        }

        ("404 Not Found", NOT_FOUND.to_string())
    }
}

/// Accept exactly `from=AAA&to=BBB`, where both codes are three uppercase letters.
fn parse_query(query: &str) -> Option<Route<'_>> {
    let rest = query.strip_prefix("from=")?;
    let (src, rest) = rest.split_at_checked(3)?;
    let dst = rest.strip_prefix("&to=")?;
    let is_code = |s: &str| s.len() == 3 && s.bytes().all(|b| b.is_ascii_uppercase());
    (is_code(src) && is_code(dst)).then_some((src, dst))
}

fn flights_json(src: &str, dst: &str, flights: &[Flight]) -> String {
    let mut json = format!(
        r#"{{"from":"{src}","to":"{dst}","count":{},"flights":["#,
        flights.len()
    );
    for (i, f) in flights.iter().enumerate() {
        if i > 0 {
            json.push(',');
        }
        write!(
            json,
            r#"{{"flight":"{}","airline":"{}","depart":"{}","arrive":"{}","price_usd":{}}}"#,
            f.flight, f.airline, f.depart, f.arrive, f.price_usd
        )
        .unwrap();
    }
    json.push_str("]}");
    json
}

fn directions_json(src: &str, dst: &str, d: &Directions) -> String {
    let mut json = format!(
        r#"{{"from":"{src}","to":"{dst}","distance_km":{},"duration_min":{},"steps":["#,
        d.distance_km, d.duration_min
    );
    for (i, step) in d.steps.iter().enumerate() {
        if i > 0 {
            json.push(',');
        }
        write!(json, r#""{step}""#).unwrap();
    }
    json.push_str("]}");
    json
}

/// Serve requests on one connection until the client closes it.
fn handle(mut stream: TcpStream, api: &Api) {
    let mut pending = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        let n = match stream.read(&mut chunk) {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        pending.extend_from_slice(&chunk[..n]);

        // A request is complete once its header block has arrived.
        while let Some(end) = pending.windows(4).position(|w| w == b"\r\n\r\n") {
            // The target is the second word of the request line: "GET /health HTTP/1.1".
            let target = std::str::from_utf8(&pending[..end])
                .ok()
                .and_then(|head| head.split(' ').nth(1))
                .unwrap_or("");
            let (status, body) = api.route(target);
            let response = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: keep-alive\r\n\r\n{body}",
                body.len()
            );
            if stream.write_all(response.as_bytes()).is_err() {
                return;
            }
            pending.drain(..end + 4);
        }

        if pending.len() > MAX_REQUEST_BYTES {
            return;
        }
    }
}

fn main() {
    let api: &'static Api = Box::leak(Box::new(Api::load()));
    let listener = TcpListener::bind(("127.0.0.1", PORT)).expect("could not bind port");
    println!("rust server listening on http://127.0.0.1:{PORT}");
    for stream in listener.incoming().flatten() {
        thread::spawn(move || handle(stream, api));
    }
}
