200000 requests over 64 keep-alive connections from 4 ab processes, per measurement.

| Endpoint | Server | Requests/sec | p99 latency (ms) | User CPU per request (µs) | System CPU per request (µs) |
| --- | --- | ---: | ---: | ---: | ---: |
| `/health` | Python | 18892 | 11 | 32.2 | 51.6 |
| `/health` | Rust | 27280 | 3 | 1.4 | 30.3 |
| `/health` | Assembly | 27824 | 3 | 0.4 | 26.2 |
| `/flights` | Python | 16752 | 12 | 38.4 | 51.9 |
| `/flights` | Rust | 27019 | 3 | 2.5 | 30.6 |
| `/flights` | Assembly | 27722 | 2 | 0.5 | 26.5 |
| `/directions` | Python | 17385 | 11 | 36.7 | 51.5 |
| `/directions` | Rust | 27167 | 3 | 2.2 | 30.6 |
| `/directions` | Assembly | 27752 | 2 | 0.4 | 26.3 |
