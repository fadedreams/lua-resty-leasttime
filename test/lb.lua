return assert(require("resty.leasttime").new({
    dict = "leasttime",
    peers = {
        { host = "127.0.0.1", port = 19001 },
        { host = "127.0.0.1", port = 19002 },
    },
}))
