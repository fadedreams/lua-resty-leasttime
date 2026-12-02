local balancer = require "ngx.balancer"

local ngx = ngx
local type = type
local setmetatable = setmetatable

local _M = { _VERSION = "0.1.0" }
local mt = { __index = _M }

-- opts.dict:  name of a lua_shared_dict
-- opts.peers: array of { host = "127.0.0.1", port = 8080, weight = 1 }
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

    local list = {}
    for i, p in ipairs(peers) do
        if type(p.host) ~= "string" or type(p.port) ~= "number" then
            return nil, "peer " .. i .. " needs host (string) and port (number)"
        end
        list[i] = {
            host = p.host,
            port = p.port,
            weight = p.weight or 1,
            name = p.host .. ":" .. p.port,
        }
    end

    return setmetatable({ dict = dict, peers = list }, mt)
end

-- phase 1 pick: plain round robin, shared across workers
function _M:pick()
    local n, err = self.dict:incr("rr", 1, 0)
    if not n then
        return nil, err
    end
    return self.peers[(n - 1) % #self.peers + 1]
end

function _M:balance()
    local peer, err = self:pick()
    if not peer then
        ngx.log(ngx.ERR, "leasttime: pick failed: ", err)
        return ngx.exit(500)
    end

    local ok, serr = balancer.set_current_peer(peer.host, peer.port)
    if not ok then
        ngx.log(ngx.ERR, "leasttime: set_current_peer failed: ", serr)
        return ngx.exit(500)
    end
end

return _M
