//! Io handles. A handle remembers which worker owns its state, so operations
//! reach the right thread.
//!
//! epoll and kqueue own sockets through per-worker registration, and IOCP
//! binds every handle to one completion port. io_uring has no per-handle
//! state, so its route stays empty and any worker can carry the op.
//!
//! `fromCompletion` recovers the owner from the request that made the handle,
//! so a continuation can submit follow-up ops to that owner even after a
//! handoff. On IOCP the completion-port association wins over the route, which
//! is only a hint once the handle has migrated.

const std = @import("std");
const request = @import("request.zig");
const io_driver = @import("driver.zig");

const Driver = io_driver.Driver;
const Request = request.Request;
const Continuation = request.Continuation;

pub const Stream = struct {
    fd: request.Handle,
    route: request.Route = .{},

    pub fn init(fd: request.Handle, owner: *Driver) Stream {
        return .{
            .fd = fd,
            .route = if (io_driver.needsOwnerRouting()) owner.route() else .{},
        };
    }

    pub fn fromCompletion(fd: request.Handle, completion: *const Request) Stream {
        return .{
            .fd = fd,
            .route = if (io_driver.needsOwnerRouting()) completion.route else .{},
        };
    }

    pub fn fillBind(self: Stream, req: *Request, address: request.Address, continuation: Continuation) void {
        req.* = .{
            .op = .{ .net_bind = .{ .fd = self.fd, .address = address } },
            .continuation = continuation,
            .route = self.route,
        };
    }

    pub fn fillListen(self: Stream, req: *Request, backlog: u16, continuation: Continuation) void {
        req.* = .{
            .op = .{ .net_listen = .{ .fd = self.fd, .backlog = backlog } },
            .continuation = continuation,
            .route = self.route,
        };
    }

    pub fn fillAccept(self: Stream, req: *Request, continuation: Continuation) void {
        req.* = .{
            .op = .{ .net_accept = .{ .fd = self.fd } },
            .continuation = continuation,
            .route = self.route,
        };
    }

    pub fn fillConnect(self: Stream, req: *Request, address: request.Address, continuation: Continuation) void {
        req.* = .{
            .op = .{ .net_connect = .{ .fd = self.fd, .address = address } },
            .continuation = continuation,
            .route = self.route,
        };
    }

    pub fn fillRecv(self: Stream, req: *Request, buffer: []u8, continuation: Continuation) void {
        req.* = .{
            .op = .{ .net_recv = .{ .fd = self.fd, .buffer = buffer } },
            .continuation = continuation,
            .route = self.route,
        };
    }

    pub fn fillSend(self: Stream, req: *Request, buffer: []const u8, continuation: Continuation) void {
        req.* = .{
            .op = .{ .net_send = .{ .fd = self.fd, .buffer = buffer } },
            .continuation = continuation,
            .route = self.route,
        };
    }

    pub fn fillClose(self: Stream, req: *Request, continuation: Continuation) void {
        req.* = .{
            .op = .{ .net_close = .{ .fd = self.fd } },
            .continuation = continuation,
            .route = self.route,
        };
    }
};

pub const File = struct {
    fd: request.Handle,
    route: request.Route = .{},

    pub fn init(fd: request.Handle, owner: *Driver) File {
        return .{
            .fd = fd,
            .route = if (io_driver.needsOwnerRouting()) owner.route() else .{},
        };
    }

    pub fn fromCompletion(fd: request.Handle, completion: *const Request) File {
        return .{
            .fd = fd,
            .route = if (io_driver.needsOwnerRouting()) completion.route else .{},
        };
    }

    pub fn fillRead(self: File, req: *Request, buffer: []u8, offset: u64, continuation: Continuation) void {
        req.* = .{
            .op = .{ .file_read = .{ .fd = self.fd, .buffer = buffer, .offset = offset } },
            .continuation = continuation,
            .route = self.route,
        };
    }

    pub fn fillWrite(self: File, req: *Request, buffer: []const u8, offset: u64, continuation: Continuation) void {
        req.* = .{
            .op = .{ .file_write = .{ .fd = self.fd, .buffer = buffer, .offset = offset } },
            .continuation = continuation,
            .route = self.route,
        };
    }

    pub fn fillClose(self: File, req: *Request, continuation: Continuation) void {
        req.* = .{
            .op = .{ .file_close = .{ .fd = self.fd } },
            .continuation = continuation,
            .route = self.route,
        };
    }
};
