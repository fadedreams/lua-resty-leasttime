#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# _OPM_IMG=<image>: run this same script inside that container
if [ -n "${_OPM_IMG:-}" ] && [ -z "${_IN_CONTAINER:-}" ]; then
    exec docker run --rm -e _IN_CONTAINER=1 \
        -v "$ROOT":/work -w /work \
        "$_OPM_IMG" bash test/run.sh
fi

if [ -n "${_IN_CONTAINER:-}" ]; then
    command -v curl >/dev/null || { apt-get update -qq && apt-get install -y -qq curl; }
fi

cd "$ROOT/test"
mkdir -p logs
: > logs/error.log

openresty -p "$PWD" -c nginx.conf
trap 'openresty -p "$PWD" -c nginx.conf -s stop' EXIT
sleep 0.5

fail() { echo "FAIL: $*"; exit 1; }

# 1. sequential: the slow peer only gets its cold-start probe
out=$(for i in $(seq 1 40); do curl -s http://127.0.0.1:19000/; done | sort | uniq -c)
a=$(echo "$out" | awk '$2=="a"{print $1}'); a=${a:-0}
b=$(echo "$out" | awk '$2=="b"{print $1}'); b=${b:-0}
echo "sequential: a=$a b=$b"
[ "$b" -le 3 ] || fail "slow peer got $b of 40 requests"

# 2. parallel: counters must return to zero (no leaks)
seq 1 40 | xargs -P 10 -I{} curl -s -o /dev/null http://127.0.0.1:19000/
sleep 0.5

stats=$(curl -s http://127.0.0.1:19000/_stats)
echo "$stats"

echo "$stats" | awk '$3 != 0 { bad = 1 } END { exit bad }' \
    || fail "in-flight counters did not return to zero"

# 3. measured latency: slow peer above fast peer
lat_a=$(echo "$stats" | awk '$1=="127.0.0.1:19001"{print $2}')
lat_b=$(echo "$stats" | awk '$1=="127.0.0.1:19002"{print $2}')
awk -v a="$lat_a" -v b="$lat_b" 'BEGIN { exit !(b > a) }' \
    || fail "expected latency of b ($lat_b) > a ($lat_a)"

# 4. down peer: clients never see an error, every answer comes from the live peer
bad=$(for i in $(seq 1 20); do
          curl -s -w ' %{http_code}\n' http://127.0.0.1:19010/
      done | awk '$1 != "a" || $2 != 200 { n++ } END { print n + 0 }')
echo "down peer: bad responses=$bad"
[ "$bad" = "0" ] || fail "$bad of 20 requests failed or came from the wrong peer"

# 5. the down peer is penalized and its counter is released
stats=$(curl -s http://127.0.0.1:19010/_stats)
echo "$stats"

lat_dead=$(echo "$stats" | awk '$1=="127.0.0.1:19099"{print $2}')
awk -v d="$lat_dead" 'BEGIN { exit !(d != "none" && d > 1) }' \
    || fail "down peer was not penalized (latency: $lat_dead)"

echo "$stats" | awk '$3 != 0 { bad = 1 } END { exit bad }' \
    || fail "in-flight counters did not return to zero after retries"

# 6. the down peer is not hammered: only a probe or two reached it
refused=$(grep -c "Connection refused" logs/error.log || true)
echo "connection attempts to down peer: $refused"
[ "$refused" -le 2 ] || fail "down peer was tried $refused times"

echo "PASS"
