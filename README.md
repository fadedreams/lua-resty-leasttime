# lua-resty-leasttime

Least-time load balancer for OpenResty, built on `balancer_by_lua`.

Each request goes to the peer with the lowest score:

    score = latency * (in-flight requests + 1) / weight

`latency` is an exponentially weighted moving average of how long that peer
took to answer, measured in `log_by_lua` and shared across workers through a
`lua_shared_dict`.

## Synopsis

```nginx
http {
    lua_package_path "/path/to/lua-resty-leasttime/lib/?.lua;;";
    lua_shared_dict leasttime 1m;

    init_worker_by_lua_block {
        local leasttime = require "resty.leasttime"
        lb = assert(leasttime.new({
            dict = "leasttime",
            peers = {
                { host = "10.0.0.1", port = 8080 },
                { host = "10.0.0.2", port = 8080, weight = 2 },
            },
        }))
    }

    upstream backend {
        server 0.0.0.1;  # placeholder, the balancer picks the real peer
        balancer_by_lua_block { lb:balance() }
    }

    server {
        listen 80;
        location / {
            proxy_pass http://backend;
            log_by_lua_block { lb:log() }
        }
    }
}
```

## Methods

### new(opts)

Returns an instance, or `nil, err`.

| option         | default    | meaning                                                      |
|----------------|------------|--------------------------------------------------------------|
| `dict`         | `leasttime`| name of the `lua_shared_dict`                                |
| `peers`        | required   | array of `{ host, port, weight }`, weight defaults to 1      |
| `mode`         | `header`   | `header`: time to first response header; `last_byte`: time to the full response |
| `alpha`        | `0.3`      | EWMA smoothing factor, `0 < alpha <= 1`                      |
| `half_life`    | `10`       | seconds for an old latency sample to lose half its weight    |
| `fail_penalty` | `5`        | latency in seconds recorded for a failed attempt             |
| `tries`        | `#peers`   | max attempts per request, capped at the number of peers      |

### balance()

Call from `balancer_by_lua`. Picks a peer and sets up retries.

### log()

Call from `log_by_lua`. Releases the in-flight count and records latency.

### stats()

Returns `{ { name, latency, inflight }, ... }`, for tests and debugging.

## Behavior

- **Cold start:** a peer with no samples scores 0, so every peer is probed
  before latency decides.
- **Decay:** latency fades with `half_life`, so a peer that was slow once gets
  traffic and a fresh measurement again.
- **Failures:** a failed attempt (connect error, timeout, or 5xx) records
  `fail_penalty` as the latency. Retries go to a peer not yet tried for that
  request, up to `tries` attempts.
- **Client aborts** (499) are ignored.
- Retries follow your `proxy_next_upstream` settings.

## Limitations

- The latency update is a read-modify-write on a shared dict. Two workers
  updating the same peer at once can lose a sample, which is harmless for an
  average.
- Peers are fixed at `new()`. Changing them needs a reload.
- Counters live in shared memory and survive `nginx -s reload`. A restart
  clears them.

## Tests

    test/run.sh

Needs `openresty` and `curl`. To run inside a container:

    _OPM_IMG=openresty/openresty:bookworm-fat test/run.sh

## Install

    opm get fadedreams/lua-resty-leasttime

## License

BSD 2-Clause. See [LICENSE](LICENSE).
