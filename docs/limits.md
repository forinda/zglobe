# Limits

Every limit Z Globe enforces, with its default and what a client gets past it.
The ones an app can change are set on `zg.server.Options`:

```zig
var server: zg.Server(App) = try .init(gpa, io, .{
    .address = try .parse("0.0.0.0", 8080),
    .limits = .{ .max_body = 8 * 1024 * 1024 },
    .request_timeout = .fromSeconds(30),
});
```

## Server options

| Option | Default | Past it | Test |
|---|---|---|---|
| `limits.max_head` | 16 KiB | 400, connection closed | `server_test`: a head over max_head is a 400 |
| `limits.max_headers` | 64 | 400 | `http_test`: limits head size and header count |
| `limits.max_body` | 2 MiB | 413, for `Content-Length` and for chunked bodies as they arrive | `server_test`: bad requests get an error; a chunked body larger than the read buffer |
| `request_timeout` | 10 s | connection closed, no answer. Covers the whole request, head and body, and an idle keep-alive wait | `server_test`: a silent client is dropped at the request timeout |
| `write_timeout` | 10 s | connection closed. Covers sending one whole response | `server_test`: a client that never reads is dropped at the write timeout |
| `max_connections` | 1024 | closed on accept | `server_test`: max_connections closes connections past it on accept |
| `max_requests_per_connection` | 1000 | the last answer has `Connection: close` | `server_test`: max_requests_per_connection closes the connection after that many |
| `shutdown_timeout` | 10 s | requests still running are closed without an answer | `server_test`: shutdown_timeout bounds a request that does not finish |

## Fixed limits

Protocol and memory bounds that have no reason to vary per app. Each is a
public constant, so code and docs can name it.

| Constant | Value | Past it | Test |
|---|---|---|---|
| `zg.http.max_chunk_size_line` | 256 bytes | 400 | `http_test`: hostile chunked bodies are refused |
| `zg.http.max_chunk_trailers` | 4 KiB | 400 | `http_test`: hostile chunked bodies are refused |
| `zg.server.linger_time`, `zg.server.linger_bytes` | 1 s, 64 KiB | after an error answer, how long and how much of the rest of the request is read and dropped before closing, so the answer is not lost to a reset | `server_test`: a head over max_head is a 400 |
| `zg.router.max_request_id_len` | 64 | an incoming `X-Request-Id` that is longer, or has other than `A-Z a-z 0-9 - _ .`, is replaced | `middleware_test`: every answer has a request id |
| `zg.schema.max_depth` | 64 | 422: "is nested too deeply" | `schema_test` |
| `zg.schema.max_errors` | 100 | checking stops; the first 100 errors are returned | `schema_test` |
| `zg.schema.max_key_len` | 64 | a longer JSON map key is cut, with `...`, in error paths | `schema_test` |
