#!/bin/bash
# Build all three servers, check they agree, then load-test each one with
# ApacheBench (ab) and print a Markdown table of the results.
#
# Several ab processes run in parallel and their results are combined, so a
# single client process is not the limit.
#
# Besides throughput, the table reports how much CPU time each server spent
# per request, split into user time (the server's own code) and system time
# (work the kernel did for it, mostly reading and writing sockets).
#
# Usage: bench/run.sh
# Tunable through the environment:
#   REQUESTS     total requests per measurement             (default 200000)
#   CONNECTIONS  total concurrent keep-alive connections    (default 64)
#   CLIENTS      parallel ab processes sharing the above    (default 4)
set -euo pipefail
cd "$(dirname "$0")/.."

REQUESTS=${REQUESTS:-200000}
CONNECTIONS=${CONNECTIONS:-64}
CLIENTS=${CLIENTS:-4}

NAMES=(Python Rust Assembly)
PORTS=(8001 8002 8003)
TARGETS=(
    "/health"
    "/flights?from=ZRH&to=JFK"
    "/directions?from=ZRH&to=GVA"
)

for port in "${PORTS[@]}"; do
    if lsof -ti "tcp:$port" -sTCP:LISTEN >/dev/null; then
        echo "port $port is already in use" >&2
        exit 1
    fi
done

make build >/dev/null

tmp=$(mktemp -d)
pids=()
trap 'kill "${pids[@]}" 2>/dev/null; wait 2>/dev/null; rm -rf "$tmp"' EXIT
python3 python/server.py >/dev/null &
pids+=($!)
./rust/target/release/server >/dev/null &
pids+=($!)
./asm/build/server &
pids+=($!)

for port in "${PORTS[@]}"; do
    until curl -s -o /dev/null "http://127.0.0.1:$port/health"; do sleep 0.1; done
done

python3 tests/conformance.py "${PORTS[@]}" >&2

# User and system CPU time a process has used so far, in seconds, as "user system".
# ps prints each as MM:SS.cc.
cpu_seconds() {
    ps -o utime= -o stime= -p "$1" | awk '{
        split($1, u, ":"); split($2, s, ":")
        print u[1] * 60 + u[2], s[1] * 60 + s[2]
    }'
}

# Run CLIENTS ab processes against a URL at once; write their reports to $tmp.
run_clients() {
    local url=$1 requests=$2 ab_pids=() c
    for c in $(seq 1 "$CLIENTS"); do
        ab -k -q -c $((CONNECTIONS / CLIENTS)) -n $((requests / CLIENTS)) "$url" \
            >"$tmp/ab.$c" 2>&1 &
        ab_pids+=($!)
    done
    for c in "${ab_pids[@]}"; do wait "$c"; done
}

echo "$REQUESTS requests over $CONNECTIONS keep-alive connections from $CLIENTS ab processes, per measurement."
echo
echo "| Endpoint | Server | Requests/sec | p99 latency (ms) | User CPU per request (µs) | System CPU per request (µs) |"
echo "| --- | --- | ---: | ---: | ---: | ---: |"
for target in "${TARGETS[@]}"; do
    for i in 0 1 2; do
        url="http://127.0.0.1:${PORTS[$i]}$target"
        run_clients "$url" 8000   # warm-up

        cpu_before=$(cpu_seconds "${pids[$i]}")
        run_clients "$url" "$REQUESTS"
        cpu_after=$(cpu_seconds "${pids[$i]}")

        if grep -L '^Failed requests: *0$' "$tmp"/ab.* | grep -q . ||
            grep -q '^Non-2xx responses:' "$tmp"/ab.*; then
            echo "ab reported errors for $url:" >&2
            cat "$tmp"/ab.* >&2
            exit 1
        fi

        # Throughput adds up across clients; for p99, report the worst client.
        rps=$(awk '/^Requests per second:/ {sum += $4} END {printf "%d", sum}' "$tmp"/ab.*)
        p99=$(awk '$1 == "99%" && $2 > max {max = $2} END {print max + 0}' "$tmp"/ab.*)
        cpu=$(echo "$cpu_before $cpu_after" | awk -v n="$REQUESTS" \
            '{printf "%.1f | %.1f", ($3 - $1) / n * 1000000, ($4 - $2) / n * 1000000}')
        echo "| \`${target%%\?*}\` | ${NAMES[$i]} | $rps | $p99 | $cpu |"
    done
done
