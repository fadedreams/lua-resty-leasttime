#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p logs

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

echo "PASS"
