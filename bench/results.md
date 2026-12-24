200000 requests over 64 keep-alive connections from 4 ab processes, per measurement.

| Endpoint | Server | Requests/sec | p99 latency (ms) | User CPU per request (µs) | System CPU per request (µs) |
| --- | --- | ---: | ---: | ---: | ---: |
| `/health` | Python | 19198 | 11 | 31.6 | 51.2 |
| `/health` | Rust | 27012 | 3 | 1.5 | 31.2 |
| `/health` | Assembly | 27402 | 3 | 0.4 | 26.5 |
| `/flights` | Python | 16729 | 12 | 38.1 | 51.5 |
| `/flights` | Rust | 27031 | 3 | 2.6 | 31.1 |
| `/flights` | Assembly | 27710 | 3 | 0.7 | 26.7 |
| `/directions` | Python | 17589 | 11 | 36.5 | 51.6 |
| `/directions` | Rust | 27155 | 3 | 2.3 | 30.4 |
| `/directions` | Assembly | 27815 | 3 | 0.5 | 26.3 |
