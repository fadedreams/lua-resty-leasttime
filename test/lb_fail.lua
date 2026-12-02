return assert(require("resty.leasttime").new({
    dict = "leasttime_fail",
    peers = {
        { host = "127.0.0.1", port = 19001 },
        { host = "127.0.0.1", port = 19099 },  -- nothing listens here
    },
    fail_penalty = 5,
}))
