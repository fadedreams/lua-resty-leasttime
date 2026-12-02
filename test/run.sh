#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p logs

openresty -p "$PWD" -c nginx.conf
trap 'openresty -p "$PWD" -c nginx.conf -s stop' EXIT
sleep 0.5

out=$(for i in $(seq 1 30); do curl -s http://127.0.0.1:19000/; done | sort | uniq -c)
echo "$out"

a=$(echo "$out" | awk '$2=="a"{print $1}')
b=$(echo "$out" | awk '$2=="b"{print $1}')

if [ "$a" = "15" ] && [ "$b" = "15" ]; then
    echo "PASS"
else
    echo "FAIL"
    exit 1
fi
