local balancer = require "ngx.balancer"

local ngx = ngx
local now = ngx.now
local type = type
local ipairs = ipairs
local tonumber = tonumber
local setmetatable = setmetatable
local gmatch = string.gmatch
local max, min, floor = math.max, math.min, math.floor

local _M = { _VERSION = "0.3.0" }
local mt = { __index = _M }

-- opts.dict:         name of a lua_shared_dict
-- opts.peers:        array of { host = "127.0.0.1", port = 8080, weight = 1 }
-- opts.mode:         "header" (time to first response header, default)
--                    or "last_byte" (time to the full response)
-- opts.alpha:        EWMA smoothing factor, 0 < alpha <= 1 (default 0.3)
-- opts.half_life:    seconds for an old sample to lose half its weight (default 10)
-- opts.fail_penalty: latency in seconds recorded for a failed attempt (default 5)
-- opts.tries:        max attempts per request, capped at #peers (default #peers)
function _M.new(opts)
    if type(opts) ~= "table" then
        return nil, "opts must be a table"
    end

    local peers = opts.peers
    if type(peers) ~= "table" or #peers == 0 then
        return nil, "opts.peers must be a non-empty array"
    end

    local dict = ngx.shared[opts.dict or "leasttime"]
    if not dict then
        return nil, "shared dict not found: " .. (opts.dict or "leasttime")
    end

    local mode = opts.mode or "header"
    if mode ~= "header" and mode ~= "last_byte" then
        return nil, "mode must be \"header\" or \"last_byte\""
    end

    local alpha = opts.alpha or 0.3
    if type(alpha) ~= "number" or alpha <= 0 or alpha > 1 then
        return nil, "alpha must be in (0, 1]"
    end

    local half_life = opts.half_life or 10
    if type(half_life) ~= "number" or half_life <= 0 then
        return nil, "half_life must be a positive number"
    end

    local fail_penalty = opts.fail_penalty or 5
    if type(fail_penalty) ~= "number" or fail_penalty <= 0 then
        return nil, "fail_penalty must be a positive number"
    end

    local list = {}
    for i, p in ipairs(peers) do
        if type(p.host) ~= "string" or type(p.port) ~= "number" then
            return nil, "peer " .. i .. " needs host (string) and port (number)"
        end
        local weight = p.weight or 1
        if type(weight) ~= "number" or weight <= 0 then
            return nil, "peer " .. i .. " weight must be a positive number"
        end
        list[i] = {
            host = p.host,
            port = p.port,
            weight = weight,
            name = p.host .. ":" .. p.port,
        }
    end

    local tries = opts.tries or #list
    if type(tries) ~= "number" or tries < 1 or tries ~= floor(tries) then
        return nil, "tries must be a positive integer"
    end

    return setmetatable({
        dict = dict,
        peers = list,
        mode = mode,
        alpha = alpha,
        half_life = half_life,
        fail_penalty = fail_penalty,
        tries = min(tries, #list),
    }, mt)
end

-- $upstream_*_time and $upstream_status can hold several values after
-- retries ("0.001, 0.200" or "0.001 : 0.200"). The last one belongs to the
-- peer that answered; "-" means no value and parses to nil.
local function last_number(s)
    if type(s) ~= "string" then
        return nil
    end
    local last
    for tok in gmatch(s, "[^,:%s]+") do
        last = tok
    end
    return last and tonumber(last)
end

-- in-flight counter ---------------------------------------------------------

function _M:inflight(peer)
    return self.dict:get("c:" .. peer.name) or 0
end

function _M:acquire(peer)
    self.dict:incr("c:" .. peer.name, 1, 0)
end

function _M:release(peer)
    local key = "c:" .. peer.name
    local n = self.dict:incr(key, -1, 0)
    if n and n < 0 then
        self.dict:set(key, 0)
    end
end

-- latency (EWMA with age decay) ---------------------------------------------

-- nil means the peer has no sample yet
function _M:latency(peer)
    local d = self.dict
    local e = d:get("e:" .. peer.name)
    if not e then
        return nil
    end
    local t = d:get("t:" .. peer.name) or now()
    local age = max(0, now() - t)
    return e * 0.5 ^ (age / self.half_life)
end

function _M:record(peer, seconds)
    local old = self:latency(peer)
    local new = old and (old + self.alpha * (seconds - old)) or seconds
    self.dict:set("e:" .. peer.name, new)
    self.dict:set("t:" .. peer.name, now())
end

-- a failed attempt counts as a very slow sample; it fades with the half-life
function _M:penalize(peer)
    self:record(peer, self.fail_penalty)
end

-- selection -----------------------------------------------------------------

-- score = latency * (in-flight + 1) / weight, lowest wins.
-- An unmeasured peer counts as latency 0, so it gets probed first.
-- The scan starts at a rotating index, so ties spread across peers.
-- Peers in `tried` (already attempted for this request) are skipped.
function _M:pick(tried)
    local peers = self.peers
    local n = #peers

    local start, err = self.dict:incr("rr", 1, 0)
    if not start then
        return nil, err
    end

    local best, best_score
    for i = 0, n - 1 do
        local p = peers[(start + i) % n + 1]
        if not (tried and tried[p.name]) then
            local lat = self:latency(p) or 0
            local score = lat * (self:inflight(p) + 1) / p.weight
            if not best_score or score < best_score then
                best, best_score = p, score
            end
        end
    end

    if not best then
        return nil, "exhausted"
    end
    return best
end

-- phases --------------------------------------------------------------------

-- balancer_by_lua; runs once per attempt, so again for every retry
function _M:balance()
    local ctx = ngx.ctx
    local prev = ctx.leasttime_peer
    local tried = ctx.leasttime_tried

    if prev then
        -- retry: the previous attempt failed
        self:release(prev)
        ctx.leasttime_peer = nil
        if balancer.get_last_failure() then
            self:penalize(prev)
        end
    else
        -- first attempt for this request
        tried = {}
        ctx.leasttime_tried = tried

        local more = self.tries - 1
        if more > 0 then
            local ok, terr = balancer.set_more_tries(more)
            if not ok then
                ngx.log(ngx.WARN, "leasttime: set_more_tries failed: ", terr)
            end
        end
    end

    local peer, err = self:pick(tried)
    if not peer then
        if err == "exhausted" then
            ngx.log(ngx.WARN, "leasttime: no untried peer left")
            return ngx.exit(502)
        end
        ngx.log(ngx.ERR, "leasttime: pick failed: ", err)
        return ngx.exit(500)
    end

    local ok, serr = balancer.set_current_peer(peer.host, peer.port)
    if not ok then
        ngx.log(ngx.ERR, "leasttime: set_current_peer failed: ", serr)
        return ngx.exit(500)
    end

    tried[peer.name] = true
    self:acquire(peer)
    ctx.leasttime_peer = peer
end

-- log_by_lua
function _M:log()
    local ctx = ngx.ctx
    local peer = ctx.leasttime_peer
    if not peer then
        return
    end
    ctx.leasttime_peer = nil
    ctx.leasttime_tried = nil

    self:release(peer)

    -- the client gave up; says nothing about the peer
    if ngx.status == 499 then
        return
    end

    local status = last_number(ngx.var.upstream_status)
    local sec = last_number(
        (self.mode == "last_byte")
            and ngx.var.upstream_response_time
            or ngx.var.upstream_header_time
    )

    if not sec or (status and status >= 500) then
        self:penalize(peer)
    else
        self:record(peer, sec)
    end
end

-- for tests and debugging
function _M:stats()
    local out = {}
    for i, p in ipairs(self.peers) do
        out[i] = {
            name = p.name,
            latency = self:latency(p),
            inflight = self:inflight(p),
        }
    end
    return out
end

return _M
