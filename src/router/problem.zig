//! Error answers as RFC 9457 problem details:
//! `{"type":"about:blank","title":"Not Found","status":404}`, sent as
//! `application/problem+json`. Validation failures add `errors`.

const std = @import("std");
const http = @import("../http.zig");
const Context = @import("context.zig").Context;
const FieldError = @import("../schema.zig").FieldError;

const log = std.log.scoped(.zglobe);

const Problem = struct {
    type: []const u8 = "about:blank",
    title: []const u8,
    status: u16,
    errors: ?[]const FieldError = null,
};

/// A problem answer with this status, and `errors` when given.
pub fn problem(ctx: *Context, status: http.Status, errors: ?[]const FieldError) error{OutOfMemory}!http.Response {
    const p: Problem = .{ .title = status.phrase(), .status = @backingInt(status), .errors = errors };
    return .{
        .status = status,
        .content_type = "application/problem+json",
        .body = try std.fmt.allocPrint(ctx.arena, "{f}", .{std.json.fmt(p, .{ .emit_null_optional_fields = false })}),
    };
}

/// The status a handler's error stands for: return `error.NotFound` and the
/// client gets a 404. Names not listed here are a 500.
pub fn statusOf(err: anyerror) ?http.Status {
    return switch (err) {
        error.BadRequest => .bad_request,
        error.Unauthorized => .unauthorized,
        error.Forbidden => .forbidden,
        error.NotFound => .not_found,
        error.Conflict => .conflict,
        error.PayloadTooLarge => .payload_too_large,
        error.UnprocessableEntity => .unprocessable_entity,
        error.NotImplemented => .not_implemented,
        error.InsufficientStorage => .insufficient_storage,
        else => null,
    };
}

/// The answer to a handler's or middleware's error. An unlisted error is a
/// 500 that names nothing to the client and is logged with the request id.
/// `error.Canceled` (the server shutting down) is passed on: no answer.
pub fn fromError(ctx: *Context, err: anyerror) error{ Canceled, OutOfMemory }!http.Response {
    if (err == error.Canceled) return error.Canceled;
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const status = statusOf(err) orelse blk: {
        log.warn("{s} {s} [{s}]: {t}", .{ @tagName(ctx.request.method), ctx.request.path, ctx.request_id, err });
        break :blk .internal_server_error;
    };
    return problem(ctx, status, null);
}
