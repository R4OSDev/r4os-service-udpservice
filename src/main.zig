const r4os = @import("r4os");
const std = @import("std");
const network = r4os.network_family.common;
const transport = r4os.network_transport;

const service_name = "UDPSVC";
const selftest_arg = "/SELFTEST";
const ping_arg = "/PING";
const service_timeout_ms: u64 = 1000;
const front_handles_max: usize = 8;
const owner_mismatch_result: i32 = -4;
const no_socket_result: i32 = -1;
const bind_in_use_result: i32 = -2;

const FrontHandle = struct {
    v6_provider: u64 = 0,
    v6_socket: u64 = 0,
    v6_generation: u64 = 0,
    dual_stack: bool = false,
    retiring: bool = false,
    typed_generation: u64 = 0,
    typed_endpoint: r4os.abi.NetworkEndpoint = .{},
    used: bool = false,
    handle: u32 = 0,
    backend_handle: u32 = 0,
    owner: r4os.abi.ProgramProcessHandle = .{},
    local_port: u16 = 0,
};

const ServiceState = struct {
    provider: u64 = 0,
    next_typed_generation: u64 = 1,
    typed_sweep_tick: u64 = 0,
    requests: u64 = 0,
    status_requests: u64 = 0,
    action_requests: u64 = 0,
    bind_requests: u64 = 0,
    lost_bind_replies: u64 = 0,
    send_requests: u64 = 0,
    recv_requests: u64 = 0,
    close_requests: u64 = 0,
    bad_ops: u64 = 0,
    bad_requests: u64 = 0,
    backend_errors: u64 = 0,
    owner_mismatches: u64 = 0,
    duplicate_binds: u64 = 0,
    cleanup_runs: u64 = 0,
    cleanup_handles: u64 = 0,
    self_tests: u64 = 0,
    next_handle: u32 = 0x80000000,
    handles: [front_handles_max]FrontHandle = .{FrontHandle{}} ** front_handles_max,
    last_result: i32 = no_socket_result,
    last_handle: u32 = 0,
    last_backend_handle: u32 = 0,
    last_port: u16 = 0,
    last_error: [32]u8 = .{0} ** 32,
    last_lifecycle_cause: u32 = r4os.abi.net_service_socket_lifecycle_unknown,
    lifecycle_closed: u64 = 0,
    lifecycle_timeout: u64 = 0,
    lifecycle_local_close: u64 = 0,
    lifecycle_would_block: u64 = 0,
    lifecycle_bad_handle: u64 = 0,
    lifecycle_dropped: u64 = 0,
};

const App = struct {
    sys: r4os.r4sys.Context,
    net: r4os.r4net.Context,
    dev: ?r4os.r4dev.Context = null,

    fn init(r4_app: *r4os.App2) ?App {
        return .{
            .sys = r4_app.system(),
            .net = r4_app.networkLowLevel() orelse return null,
            .dev = r4_app.devicesLowLevel(),
        };
    }
};

const UdpReply = struct {
    original_bytes: u32 = 0,
    result: r4os.abi.NetServiceUdpResult,
    data: []const u8 = "",
};

const FrontLookup = struct {
    ok: bool = false,
    index: usize = 0,
    entry: FrontHandle = .{},
    result: i32 = no_socket_result,
    last_error: []const u8 = "",
};

// Non-zero initializers keep R4X scratch buffers file-backed instead of BSS-only.
var service_payload_buffer: [r4os.abi.service_api_max_payload]u8 = .{0xA5} ** r4os.abi.service_api_max_payload;
var backend_response_buffer: [r4os.abi.ipc_max_message_size]u8 = .{0xA5} ** r4os.abi.ipc_max_message_size;
var backend_result_data: [r4os.abi.net_service_udp_read_max]u8 = .{0xA5} ** r4os.abi.net_service_udp_read_max;
var translated_payload: [r4os.abi.net_service_tcp_message_payload_max]u8 = .{0xA5} ** r4os.abi.net_service_tcp_message_payload_max;
var service_reply_payload: [@sizeOf(r4os.abi.NetServiceUdpResult) + r4os.abi.net_service_udp_read_max]u8 = .{0xA5} ** (@sizeOf(r4os.abi.NetServiceUdpResult) + r4os.abi.net_service_udp_read_max);
var service_status_reply: r4os.abi.NetServiceUdpStatus = .{};
var service_result_reply: r4os.abi.NetServiceUdpResult = .{};
var selftest_status_response: [@sizeOf(r4os.abi.NetServiceUdpStatus)]u8 = .{0xA5} ** @sizeOf(r4os.abi.NetServiceUdpStatus);
var selftest_result_response: [@sizeOf(r4os.abi.NetServiceUdpResult) + 32]u8 = .{0xA5} ** (@sizeOf(r4os.abi.NetServiceUdpResult) + 32);

pub fn r4_app_main(r4_app: *r4os.App2) i32 {
    var app = App.init(r4_app) orelse return r4os.abi.err_no_group;
    if (hasArg(app.sys.argsRaw(), selftest_arg) catch return r4os.abi.service_api_result_invalid) return runSelfTest(&app);
    if (hasArg(app.sys.argsRaw(), ping_arg) catch return r4os.abi.service_api_result_invalid) return runPing(&app);
    return runService(&app);
}

fn runService(app: *const App) i32 {
    if (!app.sys.hasFn("service_call")) return r4os.abi.service_api_result_invalid;

    var info: r4os.abi.ServiceInfo = .{};
    var handle: u32 = 0;
    const actual = app.sys.base.generation2 orelse return r4os.abi.err_no_group;
    const clock = r4os.inventory_reader.PlatformClock.fromContext2(actual) catch return r4os.abi.err_no_fn;
    var registration_budget = r4os.rpc_budget.Budget.fromTicks(clock.read, 100) catch |err| return r4os.rpc_budget.code(err);
    while (handle == 0 and !app.sys.programShouldClose()) {
        _ = registration_budget.remainingTicks() catch |err| {
            if (err == error.TimedOut) break;
            return r4os.rpc_budget.code(err);
        };
        const rc = app.sys.serviceEndpointRegister(service_name, 0, &info);
        if (rc == r4os.abi.service_api_result_ok and info.handle != 0) {
            handle = info.handle;
            app.sys.write("UDPSVC endpoint handle=");
            app.sys.printU64(@intCast(handle));
            app.sys.println("");
            break;
        }
        app.sys.sleepTicks(1);
    }
    if (handle == 0) {
        app.sys.println("UDPSVC endpoint registration failed");
        return r4os.abi.service_api_result_no_endpoint;
    }

    var state = ServiceState{ .provider = network.provider(app.sys) catch 0 };
    setLastError(&state, "ready");
    var service_loop = r4os.ServiceLoop.init(app.sys, handle, .{});
    while (true) {
        sweepNetworkOwners(app, &state);
        const deadline = networkSweepDeadline(app, &state);
        switch (service_loop.wait(deadline)) {
            .requests => |pending| {
                const rc = service_loop.drain(pending, handleRequest, .{ app, handle, &state });
                if (rc >= 0) continue;
                cleanupService(app, &state, "request");
                _ = app.sys.serviceEndpointUnregister(handle);
                return rc;
            },
            .idle, .deadline => {},
            .stop => break,
            .failure => |raw| {
                cleanupService(app, &state, "endpoint");
                _ = app.sys.serviceEndpointUnregister(handle);
                return raw;
            },
        }
    }

    service_loop.report(service_name);
    cleanupService(app, &state, "service-stop");
    _ = app.sys.serviceEndpointUnregister(handle);
    app.sys.println("UDPSVC stopped cleanly");
    return 0;
}

fn handleRequest(app: *const App, handle: u32, state: *ServiceState) i32 {
    var header: r4os.abi.ServiceMessageHeader = .{};
    const got = app.sys.serviceEndpointRecv(handle, &header, service_payload_buffer[0..]);
    if (got < 0) return got;
    if (got == 0 and header.magic != r4os.abi.service_api_magic) return 0;

    state.requests +%= 1;
    const payload_len: usize = @intCast(got);
    const request = service_payload_buffer[0..payload_len];
    // Status/Info remain available without granting any resource identity.
    var owner: r4os.abi.ProgramProcessHandle = .{};
    _ = app.sys.serviceEndpointClient(handle, header.request_id, &owner);
    if (header.op >= r4os.abi.network_op_info and header.op <= r4os.abi.network_op_release) return replyNetwork(app, handle, header.request_id, state, owner, header.op, request);
    return switch (header.op) {
        r4os.abi.net_service_op_status => replyTextStatus(app, handle, header.request_id, state, owner),
        r4os.abi.net_service_op_udp_status_result => replyStatusResult(app, handle, header.request_id, state, owner),
        r4os.abi.net_service_op_udp_bind,
        r4os.abi.net_service_op_udp_sendto,
        r4os.abi.net_service_op_udp_recv,
        r4os.abi.net_service_op_udp_close,
        => replyTextOperation(app, handle, header.request_id, state, owner, resultOpForTextOp(header.op), request),
        r4os.abi.net_service_op_udp_bind_result,
        r4os.abi.net_service_op_udp_sendto_result,
        r4os.abi.net_service_op_udp_recv_result,
        r4os.abi.net_service_op_udp_close_result,
        => replyStructuredOperation(app, handle, header.request_id, state, owner, header.op, request),
        else => {
            state.bad_ops +%= 1;
            return r4os.app_services.replyIfPending(app.sys, handle, header.request_id, r4os.abi.service_api_result_bad_op, "BADOP");
        },
    };
}

fn replyTextStatus(app: *const App, handle: u32, request_id: u32, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle) i32 {
    state.status_requests +%= 1;
    service_status_reply = makeStatus(app, state, owner);
    var buf: [512]u8 = .{0} ** 512;
    var w = Writer{ .out = buf[0..] };
    writeStatusText(&w, state, &service_status_reply);
    return r4os.app_services.replyIfPending(app.sys, handle, request_id, r4os.abi.service_api_result_ok, w.slice());
}

fn replyStatusResult(app: *const App, handle: u32, request_id: u32, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle) i32 {
    state.status_requests +%= 1;
    service_status_reply = makeStatus(app, state, owner);
    const bytes: [*]const u8 = @ptrCast(&service_status_reply);
    return r4os.app_services.replyIfPending(app.sys, handle, request_id, r4os.abi.service_api_result_ok, bytes[0..@sizeOf(r4os.abi.NetServiceUdpStatus)]);
}

fn replyTextOperation(app: *const App, handle: u32, request_id: u32, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, op: u16, request: []const u8) i32 {
    if (op == 0) {
        state.bad_ops +%= 1;
        return r4os.app_services.replyIfPending(app.sys, handle, request_id, r4os.abi.service_api_result_bad_op, "BADOP");
    }
    const reply = performOperation(app, state, owner, op, request, backend_result_data[0..]);
    var buf: [512]u8 = .{0} ** 512;
    var w = Writer{ .out = buf[0..] };
    writeOperationText(&w, &reply.result, reply.data);
    return replyOperation(app, handle, request_id, state, owner, op, reply.result.handle, w.slice());
}

fn replyStructuredOperation(app: *const App, handle: u32, request_id: u32, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, op: u16, request: []const u8) i32 {
    const reply = performOperation(app, state, owner, op, request, backend_result_data[0..]);
    service_result_reply = reply.result;
    const result_bytes: [*]const u8 = @ptrCast(&service_result_reply);
    @memcpy(service_reply_payload[0..@sizeOf(r4os.abi.NetServiceUdpResult)], result_bytes[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    const data_len: usize = if ((service_result_reply.flags & r4os.abi.net_service_udp_flag_data) != 0) @intCast(service_result_reply.bytes) else 0;
    if (data_len != 0) @memcpy(service_reply_payload[@sizeOf(r4os.abi.NetServiceUdpResult) .. @sizeOf(r4os.abi.NetServiceUdpResult) + data_len], reply.data[0..data_len]);
    return replyOperation(app, handle, request_id, state, owner, op, reply.result.handle, service_reply_payload[0 .. @sizeOf(r4os.abi.NetServiceUdpResult) + data_len]);
}

fn performOperation(app: *const App, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, op: u16, request: []const u8, data_out: []u8) UdpReply {
    state.action_requests +%= 1;
    if (!validOwner(owner)) return ownerMismatch(state, op, 0, 0);
    admitOwner(app, owner) catch return localError(app, state, op, 0, r4os.abi.net_service_result_bad_service, "owner-unavailable");
    return switch (op) {
        r4os.abi.net_service_op_udp_bind_result => blk: {
            state.bind_requests +%= 1;
            break :blk performBind(app, state, owner, op, request, data_out);
        },
        r4os.abi.net_service_op_udp_sendto_result => blk: {
            state.send_requests +%= 1;
            break :blk performHandleOperation(app, state, owner, op, request, data_out, false);
        },
        r4os.abi.net_service_op_udp_recv_result => blk: {
            state.recv_requests +%= 1;
            break :blk performHandleOperation(app, state, owner, op, request, data_out, false);
        },
        r4os.abi.net_service_op_udp_close_result => blk: {
            state.close_requests +%= 1;
            break :blk performHandleOperation(app, state, owner, op, request, data_out, true);
        },
        else => localError(app, state, op, 0, r4os.abi.net_service_result_bad_op, "bad-op"),
    };
}

fn performBind(app: *const App, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, op: u16, request: []const u8, data_out: []u8) UdpReply {
    if (request.len < 2) return localError(app, state, op, 0, r4os.abi.net_service_result_bad_request, "bad-request");
    const port = readLe16(request, 0);
    state.last_port = port;
    if (port == 0) return localError(app, state, op, 0, r4os.abi.net_service_result_bad_request, "bad-port");
    if (frontForPort(state, port)) |idx| {
        state.duplicate_binds +%= 1;
        if (!ownerMatches(state.handles[idx].owner, owner)) return ownerMismatch(state, op, 0, port);
        return localError(app, state, op, 0, bind_in_use_result, "bind-in-use");
    }
    if (frontHandleCount(state) == state.handles.len) return localError(app, state, op, 0, -3, "handle-full");
    var reply = backendResult(app, op, request, data_out) orelse return backendError(app, state, op, "backend");
    if (reply.result.result == 0 and (reply.result.flags & r4os.abi.net_service_udp_flag_handle_valid) != 0) {
        const backend_handle = reply.result.handle;
        const front = allocateFrontHandle(state, owner, backend_handle, port) orelse {
            return localError(app, state, op, 0, -3, "handle-full");
        };
        reply.result.handle = front;
        reply.result.dest_port = port;
        reply.result.flags |= r4os.abi.net_service_udp_flag_handle_valid;
        state.last_handle = front;
        state.last_backend_handle = backend_handle;
    }
    noteResult(state, &reply.result);
    return reply;
}

fn performHandleOperation(app: *const App, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, op: u16, request: []const u8, data_out: []u8, release_on_success: bool) UdpReply {
    if (request.len < 4) return localError(app, state, op, 0, r4os.abi.net_service_result_bad_request, "bad-request");
    const front_handle = readLe32(request, 0);
    const lookup = resolveFrontHandle(state, front_handle, owner);
    if (!lookup.ok) {
        // A previous confirmed Close may have lost its frontend reply. Only a
        // read-only acknowledgement of this boot-unique backend's absence can
        // complete a retry; an unknown live backend is never closed here.
        if (release_on_success and lookup.result == no_socket_result and front_handle != 0 and front_handle <= std.math.maxInt(i32) and backendHandleAbsent(app, front_handle))
            return closedAbsent(state, op, front_handle);
        return localError(app, state, op, front_handle, lookup.result, lookup.last_error);
    }
    if (lookup.entry.typed_generation != 0 or lookup.entry.retiring and !release_on_success)
        return localError(app, state, op, front_handle, no_socket_result, "no-socket");
    const translated = translateHandlePayload(request, lookup.entry.backend_handle) orelse return localError(app, state, op, front_handle, r4os.abi.net_service_result_bad_request, "too-large");
    var reply = backendResult(app, op, translated, data_out) orelse return backendError(app, state, op, "backend");
    if (reply.result.handle != lookup.entry.backend_handle or reply.result.action != actionForOp(op))
        return backendError(app, state, op, "backend-identity");
    reply.result.handle = front_handle;
    reply.result.dest_port = if (reply.result.dest_port != 0) reply.result.dest_port else lookup.entry.local_port;
    reply.result.flags |= r4os.abi.net_service_udp_flag_handle_valid;
    if (release_on_success) {
        state.handles[lookup.index].retiring = true;
        if (closeAcknowledged(reply.result, lookup.entry.backend_handle)) {
            releaseFrontHandleAt(state, lookup.index);
            reply.result.result = 0;
            reply.result.flags |= r4os.abi.net_service_udp_flag_ok;
            reply.result.flags = withServiceStatus(reply.result.flags, r4os.abi.net_service_status_ok);
            reply.result.service_status = r4os.abi.net_service_status_ok;
            setUdpLifecycle(&reply.result, r4os.abi.net_service_socket_lifecycle_local_close);
        }
    }
    state.last_handle = front_handle;
    state.last_backend_handle = lookup.entry.backend_handle;
    state.last_port = lookup.entry.local_port;
    noteResult(state, &reply.result);
    return reply;
}

fn backendStatus(app: *const App, out: *r4os.abi.NetServiceUdpStatus) bool {
    const got = app.net.netServiceRequest(r4os.abi.ipc_channel_net_udp, r4os.abi.net_service_op_udp_status_result, 0x53564455, "", backend_response_buffer[0..]);
    if (got <= 0) return false;
    var status: i32 = 0;
    const payload = app.net.netServicePayload(backend_response_buffer[0..@as(usize, @intCast(got))], &status) orelse return false;
    if (status != r4os.abi.net_service_result_ok or payload.len < @sizeOf(r4os.abi.NetServiceUdpStatus)) return false;
    copyStruct(out, payload[0..@sizeOf(r4os.abi.NetServiceUdpStatus)]);
    return out.magic == r4os.abi.net_service_udp_status_magic and out.version == r4os.abi.net_service_udp_status_version;
}

fn backendResult(app: *const App, op: u16, request: []const u8, data_out: []u8) ?UdpReply {
    const got = app.net.netServiceRequest(r4os.abi.ipc_channel_net_udp, op, 0x52564455, request, backend_response_buffer[0..]);
    if (got <= 0) return null;
    var status: i32 = 0;
    const payload = app.net.netServicePayload(backend_response_buffer[0..@as(usize, @intCast(got))], &status) orelse return null;
    if (status != r4os.abi.net_service_result_ok or payload.len < @sizeOf(r4os.abi.NetServiceUdpResult)) return null;
    var result = r4os.abi.NetServiceUdpResult{};
    copyStruct(&result, payload[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.magic != r4os.abi.net_service_udp_result_magic or result.version != r4os.abi.net_service_udp_result_version) return null;
    var data_len: usize = 0;
    const base = @sizeOf(r4os.abi.NetServiceUdpResult);
    const extra: usize = if (op == r4os.abi.network_op_recv) 4 else 0;
    if (payload.len < base + extra) return null;
    const original = if (extra != 0) readLe32(payload, base) else result.bytes;
    const available = payload[base + extra ..];
    if ((result.flags & r4os.abi.net_service_udp_flag_data) != 0 and result.bytes != 0) {
        data_len = @intCast(result.bytes);
        if (data_len > available.len or data_len > data_out.len) return null;
        copyBytes(data_out[0..data_len], available[0..data_len]);
    }
    return .{ .result = result, .data = data_out[0..data_len], .original_bytes = original };
}

fn backendError(app: *const App, state: *ServiceState, op: u16, label: []const u8) UdpReply {
    state.backend_errors +%= 1;
    return localError(app, state, op, 0, r4os.abi.net_service_result_bad_service, label);
}

fn localError(app: *const App, state: *ServiceState, op: u16, handle: u32, result_code: i32, reason: []const u8) UdpReply {
    _ = app;
    state.bad_requests +%= 1;
    var out = r4os.abi.NetServiceUdpResult{
        .action = actionForOp(op),
        .result = result_code,
        .flags = withServiceStatus(0, r4os.abi.net_service_status_failed),
        .handle = handle,
        .active_sockets = frontHandleCount(state),
        .max_sockets = front_handles_max,
        .service_status = r4os.abi.net_service_status_failed,
        .message_payload_max = r4os.abi.net_service_tcp_message_payload_max,
        .send_max = r4os.abi.net_service_udp_send_max,
        .recv_max = r4os.abi.net_service_udp_read_max,
    };
    if (handle != 0) out.flags |= r4os.abi.net_service_udp_flag_handle_valid;
    setUdpLifecycle(&out, lifecycleFromReason(reason));
    recordUdpLifecycle(state, out.lifecycle_cause);
    copyFixed(out.last_error[0..], reason);
    noteResult(state, &out);
    return .{ .result = out };
}

fn ownerMismatch(state: *ServiceState, op: u16, handle: u32, port: u16) UdpReply {
    state.owner_mismatches +%= 1;
    var out = r4os.abi.NetServiceUdpResult{
        .action = actionForOp(op),
        .result = owner_mismatch_result,
        .flags = withServiceStatus(0, r4os.abi.net_service_status_failed),
        .handle = handle,
        .dest_port = port,
        .active_sockets = frontHandleCount(state),
        .max_sockets = front_handles_max,
        .lifecycle_cause = r4os.abi.net_service_socket_lifecycle_owner_mismatch,
        .service_status = r4os.abi.net_service_status_failed,
        .message_payload_max = r4os.abi.net_service_tcp_message_payload_max,
        .send_max = r4os.abi.net_service_udp_send_max,
        .recv_max = r4os.abi.net_service_udp_read_max,
    };
    if (handle != 0) out.flags |= r4os.abi.net_service_udp_flag_handle_valid;
    out.flags |= r4os.abi.net_service_udp_flag_lifecycle_valid;
    recordUdpLifecycle(state, out.lifecycle_cause);
    copyFixed(out.last_error[0..], "owner-mismatch");
    noteResult(state, &out);
    return .{ .result = out };
}

fn makeStatus(app: *const App, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle) r4os.abi.NetServiceUdpStatus {
    _ = owner;
    var out = r4os.abi.NetServiceUdpStatus{};
    if (!backendStatus(app, &out)) {
        out.payload_max = 0;
        copyFixed(out.last_error[0..], "backend");
    }
    out.active_sockets = frontHandleCount(state);
    out.max_sockets = front_handles_max;
    out.message_payload_max = r4os.abi.net_service_tcp_message_payload_max;
    out.send_max = r4os.abi.net_service_udp_send_max;
    out.recv_max = r4os.abi.net_service_udp_read_max;
    out.lifecycle_closed +%= state.lifecycle_closed;
    out.lifecycle_timeout +%= state.lifecycle_timeout;
    out.lifecycle_local_close +%= state.lifecycle_local_close;
    out.lifecycle_would_block +%= state.lifecycle_would_block;
    out.lifecycle_bad_handle +%= state.lifecycle_bad_handle;
    out.lifecycle_dropped +%= state.lifecycle_dropped;
    if (state.last_lifecycle_cause != r4os.abi.net_service_socket_lifecycle_unknown) {
        out.last_lifecycle_cause = state.last_lifecycle_cause;
        out.flags |= r4os.abi.net_service_udp_status_flag_lifecycle_valid;
    }
    if (spanZ(state.last_error[0..]).len != 0) copyFixed(out.last_error[0..], spanZ(state.last_error[0..]));
    return out;
}

fn writeStatusText(w: *Writer, state: *const ServiceState, status: *const r4os.abi.NetServiceUdpStatus) void {
    w.text("sockets=");
    w.num(status.active_sockets);
    w.text("/");
    w.num(status.max_sockets);
    w.text(" queue=");
    w.num(status.queued_packets);
    w.text("/");
    w.num(status.queue_limit);
    w.text(" requests=");
    w.num(state.requests);
    w.text(" bind=");
    w.num(state.bind_requests);
    w.text(" lost_bind=");
    w.num(state.lost_bind_replies);
    w.text(" send=");
    w.num(state.send_requests);
    w.text(" recv=");
    w.num(state.recv_requests);
    w.text(" close=");
    w.num(state.close_requests);
    w.text(" dup=");
    w.num(state.duplicate_binds);
    w.text(" cleanup=");
    w.num(state.cleanup_runs);
    w.text("/");
    w.num(state.cleanup_handles);
    w.text(" drops=");
    w.num(status.drops);
    w.text(" lifecycle=");
    w.text(socketLifecycleName(status.last_lifecycle_cause));
    w.text(" bad_handle=");
    w.num(status.lifecycle_bad_handle);
    w.text(" last=");
    w.text(spanZ(status.last_error[0..]));
}

fn writeOperationText(w: *Writer, result: *const r4os.abi.NetServiceUdpResult, data: []const u8) void {
    w.text("op=");
    w.text(actionName(result.action));
    w.text(" result=");
    w.text(if (result.result == 0 and (result.flags & r4os.abi.net_service_udp_flag_ok) != 0) "ok" else "failed");
    w.text(" code=");
    w.signed(result.result);
    w.text(" status=");
    w.text(serviceStatusName(result.flags));
    if ((result.flags & r4os.abi.net_service_udp_flag_handle_valid) != 0) {
        w.text(" handle=");
        w.num(result.handle);
    }
    if ((result.flags & r4os.abi.net_service_udp_flag_remote_valid) != 0) {
        w.text(" remote=");
        w.ip(result.dest_ip);
        w.text(":");
        w.num(result.dest_port);
    } else if (result.dest_port != 0) {
        w.text(" port=");
        w.num(result.dest_port);
    }
    if (result.bytes != 0) {
        w.text(" bytes=");
        w.num(result.bytes);
    }
    if ((result.flags & r4os.abi.net_service_udp_flag_lifecycle_valid) != 0 or result.lifecycle_cause != r4os.abi.net_service_socket_lifecycle_unknown) {
        w.text(" lifecycle=");
        w.text(socketLifecycleName(result.lifecycle_cause));
    }
    if (data.len != 0) {
        w.text(" data=");
        w.text(data);
    }
    w.text(" last=");
    w.text(spanZ(result.last_error[0..]));
}

fn allocateFrontHandle(state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, backend_handle: u32, local_port: u16) ?u32 {
    if (!validOwner(owner) or backend_handle > std.math.maxInt(i32)) return null;
    if (backend_handle != 0) for (state.handles) |entry| {
        if (entry.used and entry.backend_handle == backend_handle) return null;
    };
    for (&state.handles) |*entry| {
        if (entry.used) continue;
        // Kernel IPv4 handles are never reused during this boot, including
        // provider restarts. Typed IPv6 uses the disjoint upper half and must
        // additionally present its service provider and socket generation.
        const handle = if (backend_handle != 0) backend_handle else nextFrontHandle(state) orelse return null;
        entry.* = .{ .used = true, .handle = handle, .backend_handle = backend_handle, .owner = owner, .local_port = local_port };
        return handle;
    }
    return null;
}

fn nextFrontHandle(state: *ServiceState) ?u32 {
    const handle = state.next_handle;
    if (handle < 0x80000000) return null;
    state.next_handle = std.math.add(u32, handle, 1) catch 0;
    return handle;
}

fn resolveFrontHandle(state: *ServiceState, handle: u32, owner: r4os.abi.ProgramProcessHandle) FrontLookup {
    var i: usize = 0;
    while (i < state.handles.len) : (i += 1) {
        const entry = state.handles[i];
        if (!entry.used or entry.handle != handle) continue;
        if (!ownerMatches(entry.owner, owner)) {
            state.owner_mismatches +%= 1;
            return .{ .result = owner_mismatch_result, .last_error = "owner-mismatch" };
        }
        return .{ .ok = true, .index = i, .entry = entry, .result = 0, .last_error = "" };
    }
    return .{ .result = no_socket_result, .last_error = "no-socket" };
}

fn releaseFrontHandleAt(state: *ServiceState, index: usize) void {
    if (index >= state.handles.len) return;
    state.handles[index] = .{};
}

fn translateHandlePayload(payload: []const u8, backend_handle: u32) ?[]const u8 {
    if (payload.len > translated_payload.len or payload.len < 4) return null;
    copyBytes(translated_payload[0..payload.len], payload);
    writeLe32(translated_payload[0..], 0, backend_handle);
    return translated_payload[0..payload.len];
}

fn frontForPort(state: *const ServiceState, port: u16) ?usize {
    var i: usize = 0;
    while (i < state.handles.len) : (i += 1) {
        if (state.handles[i].used and state.handles[i].local_port == port) return i;
    }
    return null;
}

fn cleanupService(app: *const App, state: *ServiceState, reason: []const u8) void {
    state.cleanup_runs +%= 1;
    // Stop retains the actual service/state until all exact backends have
    // acknowledged disposal. No optimistic exit, and no busy retry loop.
    while (frontHandleCount(state) != 0) {
        for (&state.handles, 0..) |*entry, i| {
            if (!entry.used) continue;
            entry.retiring = true;
            if (retireFront(app, entry)) {
                releaseFrontHandleAt(state, i);
                state.cleanup_handles +%= 1;
            }
        }
        if (frontHandleCount(state) != 0) app.sys.sleepTicks(@max(1, app.sys.ticksFromMilliseconds(100)));
    }
    setLastError(state, reason);
}

fn closeAcknowledged(result: r4os.abi.NetServiceUdpResult, backend_handle: u32) bool {
    return result.action == r4os.abi.net_service_udp_action_close and result.handle == backend_handle and (result.result == 0 or result.result == no_socket_result and result.lifecycle_cause == r4os.abi.net_service_socket_lifecycle_bad_handle);
}

fn backendHandleAbsent(app: *const App, handle: u32) bool {
    var request: [4]u8 = undefined;
    writeLe32(&request, 0, handle);
    const reply = backendResult(app, r4os.abi.net_service_op_udp_status_result, &request, backend_result_data[0..]) orelse return false;
    return reply.result.handle == handle and reply.result.result == no_socket_result and reply.result.lifecycle_cause == r4os.abi.net_service_socket_lifecycle_bad_handle;
}

fn closedAbsent(state: *ServiceState, op: u16, handle: u32) UdpReply {
    var out: r4os.abi.NetServiceUdpResult = .{ .action = actionForOp(op), .handle = handle, .result = 0, .flags = withServiceStatus(r4os.abi.net_service_udp_flag_ok | r4os.abi.net_service_udp_flag_handle_valid, r4os.abi.net_service_status_ok), .service_status = r4os.abi.net_service_status_ok, .active_sockets = frontHandleCount(state), .max_sockets = front_handles_max };
    setUdpLifecycle(&out, r4os.abi.net_service_socket_lifecycle_local_close);
    copyFixed(&out.last_error, "close-absent");
    noteResult(state, &out);
    return .{ .result = out };
}

fn retireFront(app: *const App, entry: *FrontHandle) bool {
    entry.retiring = true;
    if (entry.v6_provider != 0) return retireNetwork6(app, entry);
    if (entry.backend_handle == 0) return true;
    return closeTypedBackend(app, entry.backend_handle);
}

fn replyOperation(app: *const App, endpoint: u32, request_id: u32, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, op: u16, front: u32, payload: []const u8) i32 {
    const rc = app.sys.serviceEndpointReply(endpoint, request_id, 0, payload);
    if (op == r4os.abi.net_service_op_udp_bind_result and front != 0) {
        const lookup = resolveFrontHandle(state, front, owner);
        if (lookup.ok and (rc != 0 or network.ownerGone(app.sys, owner))) {
            if (rc != 0) state.lost_bind_replies +%= 1;
            state.handles[lookup.index].retiring = true;
            if (retireFront(app, &state.handles[lookup.index])) releaseFrontHandleAt(state, lookup.index);
        }
    }
    return finishReply(state, rc);
}

fn noteResult(state: *ServiceState, result: *const r4os.abi.NetServiceUdpResult) void {
    state.last_result = result.result;
    if (result.handle != 0) state.last_handle = result.handle;
    if (result.dest_port != 0) state.last_port = result.dest_port;
    const last = spanZ(result.last_error[0..]);
    if (last.len != 0) {
        copyFixed(state.last_error[0..], last);
    } else {
        copyFixed(state.last_error[0..], if (result.result == 0) serviceStatusName(result.flags) else "failed");
    }
    rememberUdpLifecycle(state, result.lifecycle_cause);
}

fn frontHandleCount(state: *const ServiceState) u32 {
    var count: u32 = 0;
    var i: usize = 0;
    while (i < state.handles.len) : (i += 1) {
        if (state.handles[i].used) count += 1;
    }
    return count;
}

fn validOwner(owner: r4os.abi.ProgramProcessHandle) bool {
    return owner.instance_id != 0 and owner.generation != 0 and owner.reserved == 0;
}

fn ownerMatches(entry_owner: r4os.abi.ProgramProcessHandle, request_owner: r4os.abi.ProgramProcessHandle) bool {
    return validOwner(entry_owner) and validOwner(request_owner) and transport.sameProcess(entry_owner, request_owner);
}

fn admitOwner(app: *const App, owner: r4os.abi.ProgramProcessHandle) network.Error!void {
    if (!validOwner(owner)) return error.BadSocket;
    var info: r4os.abi.ProgramInstanceInfo = .{};
    const rc = app.sys.programHandleStatus(&owner, &info);
    if (rc == r4os.abi.program_handle_error_not_found or rc == r4os.abi.program_handle_error_stale or rc == 0 and info.state == @intFromEnum(r4os.abi.ProgramInstanceState.done)) return error.BadSocket;
    if (rc != 0) return error.Backend;
}

fn resultOpForTextOp(op: u16) u16 {
    return switch (op) {
        r4os.abi.net_service_op_udp_bind => r4os.abi.net_service_op_udp_bind_result,
        r4os.abi.net_service_op_udp_sendto => r4os.abi.net_service_op_udp_sendto_result,
        r4os.abi.net_service_op_udp_recv => r4os.abi.net_service_op_udp_recv_result,
        r4os.abi.net_service_op_udp_close => r4os.abi.net_service_op_udp_close_result,
        else => 0,
    };
}

fn actionForOp(op: u16) u16 {
    return switch (op) {
        r4os.abi.net_service_op_udp_bind_result => r4os.abi.net_service_udp_action_bind,
        r4os.abi.net_service_op_udp_sendto_result => r4os.abi.net_service_udp_action_sendto,
        r4os.abi.net_service_op_udp_recv_result => r4os.abi.net_service_udp_action_recv,
        r4os.abi.net_service_op_udp_close_result => r4os.abi.net_service_udp_action_close,
        else => 0,
    };
}

fn actionName(action: u16) []const u8 {
    return switch (action) {
        r4os.abi.net_service_udp_action_bind => "bind",
        r4os.abi.net_service_udp_action_sendto => "sendto",
        r4os.abi.net_service_udp_action_recv => "recv",
        r4os.abi.net_service_udp_action_close => "close",
        else => "unknown",
    };
}

fn serviceStatusCode(flags: u32) u32 {
    return (flags & r4os.abi.net_service_status_mask) >> r4os.abi.net_service_status_shift;
}

fn serviceStatusName(flags: u32) []const u8 {
    return switch (serviceStatusCode(flags)) {
        r4os.abi.net_service_status_idle => "idle",
        r4os.abi.net_service_status_pending => "pending",
        r4os.abi.net_service_status_ok => "ok",
        r4os.abi.net_service_status_timeout => "timeout",
        r4os.abi.net_service_status_failed => "failed",
        r4os.abi.net_service_status_cancelled => "cancelled",
        r4os.abi.net_service_status_would_block => "would-block",
        else => "failed",
    };
}

fn withServiceStatus(flags: u32, status: u32) u32 {
    return (flags & ~r4os.abi.net_service_status_mask) | (status << r4os.abi.net_service_status_shift);
}

fn setUdpLifecycle(out: *r4os.abi.NetServiceUdpResult, cause: u32) void {
    if (cause == r4os.abi.net_service_socket_lifecycle_unknown) return;
    out.lifecycle_cause = cause;
    out.flags |= r4os.abi.net_service_udp_flag_lifecycle_valid;
}

fn lifecycleFromReason(reason: []const u8) u32 {
    if (contains(reason, "owner-mismatch")) return r4os.abi.net_service_socket_lifecycle_owner_mismatch;
    if (contains(reason, "no-socket") or contains(reason, "bad-handle") or contains(reason, "handle-full")) return r4os.abi.net_service_socket_lifecycle_bad_handle;
    if (contains(reason, "would-block")) return r4os.abi.net_service_socket_lifecycle_would_block;
    if (contains(reason, "timeout")) return r4os.abi.net_service_socket_lifecycle_timeout;
    if (contains(reason, "close")) return r4os.abi.net_service_socket_lifecycle_local_close;
    if (contains(reason, "drop")) return r4os.abi.net_service_socket_lifecycle_dropped;
    return r4os.abi.net_service_socket_lifecycle_unknown;
}

fn rememberUdpLifecycle(state: *ServiceState, cause: u32) void {
    if (cause == r4os.abi.net_service_socket_lifecycle_unknown) return;
    state.last_lifecycle_cause = cause;
}

fn recordUdpLifecycle(state: *ServiceState, cause: u32) void {
    rememberUdpLifecycle(state, cause);
    switch (cause) {
        r4os.abi.net_service_socket_lifecycle_closed => state.lifecycle_closed +%= 1,
        r4os.abi.net_service_socket_lifecycle_timeout => state.lifecycle_timeout +%= 1,
        r4os.abi.net_service_socket_lifecycle_local_close => state.lifecycle_local_close +%= 1,
        r4os.abi.net_service_socket_lifecycle_would_block => state.lifecycle_would_block +%= 1,
        r4os.abi.net_service_socket_lifecycle_bad_handle => state.lifecycle_bad_handle +%= 1,
        r4os.abi.net_service_socket_lifecycle_dropped => state.lifecycle_dropped +%= 1,
        else => {},
    }
}

fn socketLifecycleName(cause: u32) []const u8 {
    return switch (cause) {
        r4os.abi.net_service_socket_lifecycle_active => "active",
        r4os.abi.net_service_socket_lifecycle_closed => "closed",
        r4os.abi.net_service_socket_lifecycle_reset => "reset",
        r4os.abi.net_service_socket_lifecycle_timeout => "timeout",
        r4os.abi.net_service_socket_lifecycle_peer_gone => "peer-gone",
        r4os.abi.net_service_socket_lifecycle_local_abort => "local-abort",
        r4os.abi.net_service_socket_lifecycle_local_close => "local-close",
        r4os.abi.net_service_socket_lifecycle_pending_close => "pending-close",
        r4os.abi.net_service_socket_lifecycle_would_block => "would-block",
        r4os.abi.net_service_socket_lifecycle_bad_handle => "bad-handle",
        r4os.abi.net_service_socket_lifecycle_owner_mismatch => "owner-mismatch",
        r4os.abi.net_service_socket_lifecycle_listener => "listener",
        r4os.abi.net_service_socket_lifecycle_dropped => "dropped",
        else => "unknown",
    };
}

fn runPing(app: *const App) i32 {
    app.sys.println("UDPSVC ping");
    var handle: u32 = 0;
    if (!ensureRunningAndOpen(app, &handle)) {
        app.sys.println("UDPSVC ping failed");
        return 1;
    }
    defer _ = app.sys.serviceClose(handle);

    var header: r4os.abi.ServiceMessageHeader = .{};
    const got = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_status_result, "", &header, selftest_status_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (got != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpStatus))) or header.status != r4os.abi.service_api_result_ok) {
        app.sys.println("UDPSVC ping failed");
        return 1;
    }
    var status = r4os.abi.NetServiceUdpStatus{};
    copyStruct(&status, selftest_status_response[0..]);
    if (status.magic != r4os.abi.net_service_udp_status_magic or status.version != r4os.abi.net_service_udp_status_version) {
        app.sys.println("UDPSVC ping failed");
        return 1;
    }
    app.sys.println("UDPSVC ping: OK");
    return 0;
}

fn runSelfTest(app: *const App) i32 {
    app.sys.println("UDPSVC selftest");
    if (!app.sys.hasFn("service_start")) return fail(app, "manager-api");
    if (!app.sys.hasFn("service_call")) return fail(app, "service-api");
    if (!localContractSelfTest(app)) return fail(app, "local-contract");

    var handle: u32 = 0;
    if (!ensureRunningAndOpen(app, &handle)) return fail(app, "open");

    var header: r4os.abi.ServiceMessageHeader = .{};
    const status_got = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_status_result, "", &header, selftest_status_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (status_got != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpStatus))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "status");
    var status = r4os.abi.NetServiceUdpStatus{};
    copyStruct(&status, selftest_status_response[0..]);
    if (status.magic != r4os.abi.net_service_udp_status_magic or status.version != r4os.abi.net_service_udp_status_version) return fail(app, "status-magic");
    if (status.max_sockets != front_handles_max or status.send_max == 0 or status.recv_max == 0) return fail(app, "status-limits");

    var text_response: [256]u8 = .{0} ** 256;
    const text_got = app.sys.serviceCall(handle, r4os.abi.net_service_op_status, "", &header, text_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (text_got <= 0 or header.status != r4os.abi.service_api_result_ok) return fail(app, "text-status");
    if (!contains(text_response[0..@intCast(text_got)], "sockets=")) return fail(app, "text-sockets");

    var small: [8]u8 = .{0} ** 8;
    const bad_op = app.sys.serviceCall(handle, 0xFFFF, "", &header, small[0..], app.sys.ticksFromMilliseconds(100));
    if (bad_op < 0 or header.status != r4os.abi.service_api_result_bad_op) return fail(app, "bad-op");

    const structured_port: u16 = 65054;
    var bind_request: [2]u8 = .{0} ** 2;
    writeLe16(bind_request[0..], 0, structured_port);
    const bind_got = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_bind_result, bind_request[0..], &header, selftest_result_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (bind_got != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpResult))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "bind");
    var result = r4os.abi.NetServiceUdpResult{};
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result != 0 or result.action != r4os.abi.net_service_udp_action_bind or (result.flags & r4os.abi.net_service_udp_flag_handle_valid) == 0) return fail(app, "bind-result");
    const udp_handle = result.handle;

    const dup_got = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_bind_result, bind_request[0..], &header, selftest_result_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (dup_got != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpResult))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "duplicate-bind");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result == 0 or result.action != r4os.abi.net_service_udp_action_bind) return fail(app, "duplicate-bind-result");

    var recv_request: [6]u8 = .{0} ** 6;
    writeLe32(recv_request[0..], 0, udp_handle);
    writeLe16(recv_request[0..], 4, 32);
    const recv_got = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_recv_result, recv_request[0..], &header, selftest_result_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (recv_got != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpResult))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "recv");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result != 0 or result.action != r4os.abi.net_service_udp_action_recv or serviceStatusCode(result.flags) != r4os.abi.net_service_status_would_block) return fail(app, "recv-would-block");

    var send_request: [16]u8 = .{0} ** 16;
    writeLe32(send_request[0..], 0, udp_handle);
    send_request[4] = 127;
    send_request[5] = 0;
    send_request[6] = 0;
    send_request[7] = 1;
    writeLe16(send_request[0..], 8, 9);
    send_request[10] = 'u';
    send_request[11] = 'd';
    send_request[12] = 'p';
    const send_got = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_sendto_result, send_request[0..13], &header, selftest_result_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (send_got != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpResult))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "sendto");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.action != r4os.abi.net_service_udp_action_sendto or (result.flags & r4os.abi.net_service_udp_flag_handle_valid) == 0 or result.requested_bytes != 3) return fail(app, "sendto-result");

    var close_request: [4]u8 = .{0} ** 4;
    writeLe32(close_request[0..], 0, udp_handle);
    const close_got = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_close_result, close_request[0..], &header, selftest_result_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (close_got != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpResult))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "close");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result != 0 or result.action != r4os.abi.net_service_udp_action_close) return fail(app, "close-result");

    const restart_port: u16 = 65055;
    writeLe16(bind_request[0..], 0, restart_port);
    const restart_bind = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_bind_result, bind_request[0..], &header, selftest_result_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (restart_bind != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpResult))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "restart-bind");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result != 0) return fail(app, "restart-bind-result");
    const old_restart_handle = result.handle;
    const old_provider = selfTestProvider(app) orelse return fail(app, "restart-provider-before");

    _ = app.sys.serviceClose(handle);
    var info: r4os.abi.ServiceInfo = .{};
    const restart = app.sys.serviceRestart(service_name, &info);
    if (restart != r4os.abi.service_api_result_ok or info.state != r4os.abi.service_state_running) return fail(app, "restart");
    if (!ensureRunningAndOpen(app, &handle)) return fail(app, "reopen");
    defer _ = app.sys.serviceClose(handle);

    const after_status = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_status_result, "", &header, selftest_status_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (after_status != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpStatus))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "after-status");
    copyStruct(&status, selftest_status_response[0..]);
    if (status.active_sockets != 0) return fail(app, "restart-cleanup");
    const new_provider = selfTestProvider(app) orelse return fail(app, "restart-provider-after");
    if (old_provider == new_provider) return fail(app, "restart-provider-reused");
    const rebound = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_bind_result, &bind_request, &header, &selftest_result_response, app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (rebound != @sizeOf(r4os.abi.NetServiceUdpResult) or header.status != 0) return fail(app, "restart-rebind");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result != 0 or result.handle == 0 or result.handle == old_restart_handle) return fail(app, "restart-front-alias");
    const new_restart_handle = result.handle;
    writeLe32(&recv_request, 0, old_restart_handle);
    const old_recv = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_recv_result, &recv_request, &header, &selftest_result_response, app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (old_recv != @sizeOf(r4os.abi.NetServiceUdpResult) or header.status != 0) return fail(app, "restart-old-recv");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result == 0) return fail(app, "restart-old-adopted");
    writeLe32(&close_request, 0, old_restart_handle);
    const absent_close = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_close_result, &close_request, &header, &selftest_result_response, app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (absent_close != @sizeOf(r4os.abi.NetServiceUdpResult) or header.status != 0) return fail(app, "restart-old-close");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result != 0 or result.handle != old_restart_handle) return fail(app, "restart-absence-ACK");
    writeLe32(&recv_request, 0, new_restart_handle);
    const new_recv = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_recv_result, &recv_request, &header, &selftest_result_response, app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (new_recv != @sizeOf(r4os.abi.NetServiceUdpResult) or header.status != 0) return fail(app, "restart-new-recv");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result != 0 or result.handle != new_restart_handle or result.service_status != r4os.abi.net_service_status_would_block) return fail(app, "restart-new-touched");
    writeLe32(&close_request, 0, new_restart_handle);
    const new_close = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_close_result, &close_request, &header, &selftest_result_response, app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (new_close != @sizeOf(r4os.abi.NetServiceUdpResult) or header.status != 0) return fail(app, "restart-new-close");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result != 0) return fail(app, "restart-new-close-ACK");
    app.sys.println("UDPSVC selftest: real provider restart, nonreused front, exact absence ACK and independent new socket OK");

    writeLe32(recv_request[0..], 0, 0xCAFE5510);
    const stale_got = app.sys.serviceCall(handle, r4os.abi.net_service_op_udp_recv_result, recv_request[0..], &header, selftest_result_response[0..], app.sys.ticksFromMilliseconds(service_timeout_ms));
    if (stale_got != @as(i32, @intCast(@sizeOf(r4os.abi.NetServiceUdpResult))) or header.status != r4os.abi.service_api_result_ok) return fail(app, "stale");
    copyStruct(&result, selftest_result_response[0..@sizeOf(r4os.abi.NetServiceUdpResult)]);
    if (result.result == 0 or result.action != r4os.abi.net_service_udp_action_recv) return fail(app, "stale-result");

    app.sys.println("UDPSVC selftest: OK");
    return 0;
}

fn selfTestProvider(app: *const App) ?u64 {
    var client: r4os.network_family.Client = undefined;
    if (r4os.network_family.Client.connectProvider(app.sys, .udp, &client) != 0) return null;
    defer _ = client.close();
    var info: r4os.abi.NetworkProviderInfo = .{};
    if (client.info(&info) != 0 or info.provider == 0) return null;
    return info.provider;
}

fn localContractSelfTest(app: *const App) bool {
    var state = ServiceState{};
    setLastError(&state, "selftest");
    const front = allocateFrontHandle(&state, .{ .instance_id = 11, .generation = 1 }, 41, 65056) orelse return false;
    if (front == 0 or frontHandleCount(&state) != 1) return false;
    const original: r4os.abi.ProgramProcessHandle = .{ .instance_id = 11, .generation = 1 };
    const replacement: r4os.abi.ProgramProcessHandle = .{ .instance_id = 11, .generation = 2 };
    if (ownerMatches(original, replacement) or ownerMatches(original, .{}) or ownerMatches(.{}, original)) return false;
    if (resolveFrontHandle(&state, front, replacement).result != owner_mismatch_result or resolveFrontHandle(&state, front, .{}).result != owner_mismatch_result) return false;
    if (allocateFrontHandle(&state, .{}, 42, 65057) != null or allocateFrontHandle(&state, original, 0x80000000, 65057) != null) return false;
    if (allocateFrontHandle(&state, original, 41, 65057) != null or front != 41) return false;
    if (resolveFrontHandle(&state, front, .{ .instance_id = 22, .generation = 1 }).result != owner_mismatch_result) return false;
    const ok_lookup = resolveFrontHandle(&state, front, .{ .instance_id = 11, .generation = 1 });
    if (!ok_lookup.ok or ok_lookup.entry.backend_handle != 41 or ok_lookup.entry.local_port != 65056) return false;
    if (frontForPort(&state, 65056) == null) return false;
    releaseFrontHandleAt(&state, ok_lookup.index);
    if (frontHandleCount(&state) != 0) return false;
    state.next_handle = std.math.maxInt(u32);
    if (nextFrontHandle(&state) != std.math.maxInt(u32) or nextFrontHandle(&state) != null or state.next_handle != 0) return false;
    state.next_typed_generation = std.math.maxInt(u64);
    const last_generation = takeTypedGeneration(&state) orelse return false;
    if (last_generation != std.math.maxInt(u64) or takeTypedGeneration(&state) != null) return false;
    if (!ownerObservationSelfTest(original) or !retirementSelfTest(original)) return false;
    var ack: r4os.abi.NetServiceUdpResult = .{ .action = r4os.abi.net_service_udp_action_close, .handle = 41, .result = 0 };
    if (!closeAcknowledged(ack, 41) or closeAcknowledged(ack, 42)) return false;
    ack.result = r4os.abi.net_service_result_bad_service;
    if (closeAcknowledged(ack, 41)) return false;
    ack.result = no_socket_result;
    if (closeAcknowledged(ack, 41)) return false;
    ack.lifecycle_cause = r4os.abi.net_service_socket_lifecycle_bad_handle;
    if (!closeAcknowledged(ack, 41)) return false;

    var result = localError(app, &state, r4os.abi.net_service_op_udp_bind_result, 0, bind_in_use_result, "bind-in-use").result;
    if (result.magic != r4os.abi.net_service_udp_result_magic or result.result != bind_in_use_result) return false;
    if (serviceStatusCode(result.flags) != r4os.abi.net_service_status_failed) return false;
    result = ownerMismatch(&state, r4os.abi.net_service_op_udp_close_result, 9, 65057).result;
    if (result.result != owner_mismatch_result or serviceStatusCode(result.flags) != r4os.abi.net_service_status_failed) return false;

    service_status_reply = makeStatus(app, &state, .{ .instance_id = 11, .generation = 1 });
    if (service_status_reply.magic != r4os.abi.net_service_udp_status_magic or service_status_reply.max_sockets != front_handles_max) return false;

    var buf: [256]u8 = .{0} ** 256;
    var w = Writer{ .out = buf[0..] };
    writeStatusText(&w, &state, &service_status_reply);
    return contains(w.slice(), "sockets=");
}

fn takeTypedGeneration(state: *ServiceState) ?u64 {
    const generation = state.next_typed_generation;
    if (generation == 0) return null;
    state.next_typed_generation = std.math.add(u64, generation, 1) catch 0;
    return generation;
}

// Explicitly simulated status observations complement the separate real
// Kernel process-ID reuse probe. Busy/unknown must never retire a resource.
fn ownerObservationSelfTest(owner: r4os.abi.ProgramProcessHandle) bool {
    const Observation = struct {
        rc: i32,
        state: u8 = 0,
        pub fn programHandleStatus(self: @This(), _: *const r4os.abi.ProgramProcessHandle, out: *r4os.abi.ProgramInstanceInfo) i32 {
            out.state = self.state;
            return self.rc;
        }
    };
    for ([_]i32{ r4os.abi.program_handle_error_would_block, r4os.abi.err_no_fn, r4os.abi.program_handle_error_invalid }) |rc| {
        if (network.ownerGone(Observation{ .rc = rc }, owner)) return false;
    }
    if (!network.ownerGone(Observation{ .rc = r4os.abi.program_handle_error_not_found }, owner) or
        !network.ownerGone(Observation{ .rc = r4os.abi.program_handle_error_stale }, owner) or
        !network.ownerGone(Observation{ .rc = 0, .state = @intFromEnum(r4os.abi.ProgramInstanceState.done) }, owner) or
        network.ownerGone(Observation{ .rc = 0 }, owner)) return false;
    return true;
}

fn ensureRunningAndOpen(app: *const App, out_handle: *u32) bool {
    const actual = app.sys.base.generation2 orelse return false;
    const clock = r4os.inventory_reader.PlatformClock.fromContext2(actual) catch return false;
    var open_budget = r4os.rpc_budget.Budget.fromTicks(clock.read, 160) catch return false;
    var info: r4os.abi.ServiceInfo = .{};
    const status = app.sys.serviceStatus(service_name, &info);
    if (status != r4os.abi.service_api_result_ok) return false;
    if (info.state != r4os.abi.service_state_running) {
        const start = app.sys.serviceStart(service_name, &info);
        if (start != r4os.abi.service_api_result_ok) return false;
    }
    while (!app.sys.programShouldClose()) {
        _ = open_budget.remainingTicks() catch return false;
        const open_rc = app.sys.serviceOpen(service_name, &info);
        if (open_rc == r4os.abi.service_api_result_ok and info.handle != 0) {
            out_handle.* = info.handle;
            return true;
        }
        app.sys.sleepTicks(1);
    }
    return false;
}

fn fail(app: *const App, label: []const u8) i32 {
    app.sys.write("UDPSVC selftest FAILED: ");
    app.sys.println(label);
    return 1;
}

fn hasArg(args: [*:0]const u8, wanted: []const u8) r4os.arguments.Error!bool {
    const raw = std.mem.span(args);
    var failure: r4os.arguments.Failure = .{};
    var cursor = try r4os.arguments.ArgCursor.init(raw, .{ .quotes = @intFromEnum(r4os.arguments.Quotes.none), .max_bytes = 256 }, &failure);
    while (try cursor.next()) |token| {
        if (std.ascii.eqlIgnoreCase(try token.bytes(raw), wanted)) return true;
    }
    return false;
}

fn equalsIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var i: usize = 0;
    while (i < a.len) : (i += 1) {
        if (upper(a[i]) != upper(b[i])) return false;
    }
    return true;
}

fn upper(ch: u8) u8 {
    if (ch >= 'a' and ch <= 'z') return ch - ('a' - 'A');
    return ch;
}

fn readLe16(data: []const u8, offset: usize) u16 {
    return @as(u16, data[offset]) | (@as(u16, data[offset + 1]) << 8);
}

fn readLe32(data: []const u8, offset: usize) u32 {
    return @as(u32, data[offset]) |
        (@as(u32, data[offset + 1]) << 8) |
        (@as(u32, data[offset + 2]) << 16) |
        (@as(u32, data[offset + 3]) << 24);
}

fn writeLe16(out: []u8, offset: usize, value: u16) void {
    out[offset] = @truncate(value & 0x00FF);
    out[offset + 1] = @truncate(value >> 8);
}

fn writeLe32(out: []u8, offset: usize, value: u32) void {
    out[offset] = @truncate(value & 0x000000FF);
    out[offset + 1] = @truncate((value >> 8) & 0x000000FF);
    out[offset + 2] = @truncate((value >> 16) & 0x000000FF);
    out[offset + 3] = @truncate((value >> 24) & 0x000000FF);
}

fn copyStruct(out: anytype, data: []const u8) void {
    const out_bytes: [*]u8 = @ptrCast(out);
    const size = @sizeOf(@TypeOf(out.*));
    const len = @min(size, data.len);
    var i: usize = 0;
    while (i < len) : (i += 1) out_bytes[i] = data[i];
}

fn copyBytes(out: []u8, value: []const u8) void {
    var i: usize = 0;
    const len = @min(out.len, value.len);
    while (i < len) : (i += 1) out[i] = value[i];
}

fn copyFixed(out: []u8, value: []const u8) void {
    @memset(out, 0);
    if (out.len == 0) return;
    const len = @min(out.len - 1, value.len);
    if (len != 0) copyBytes(out[0..len], value[0..len]);
}

fn setLastError(state: *ServiceState, value: []const u8) void {
    copyFixed(state.last_error[0..], value);
}

fn spanZ(data: []const u8) []const u8 {
    var len: usize = 0;
    while (len < data.len and data[len] != 0) : (len += 1) {}
    return data[0..len];
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and haystack[i + j] == needle[j]) : (j += 1) {}
        if (j == needle.len) return true;
    }
    return false;
}

const Writer = struct {
    out: []u8,
    pos: usize = 0,

    fn text(self: *Writer, value: []const u8) void {
        if (self.pos >= self.out.len) return;
        const len = @min(value.len, self.out.len - self.pos);
        if (len != 0) copyBytes(self.out[self.pos .. self.pos + len], value[0..len]);
        self.pos += len;
    }

    fn num(self: *Writer, value: anytype) void {
        var buf: [32]u8 = undefined;
        var v: u64 = @intCast(value);
        var i: usize = buf.len;
        if (v == 0) {
            self.text("0");
            return;
        }
        while (v != 0 and i > 0) {
            i -= 1;
            buf[i] = '0' + @as(u8, @intCast(v % 10));
            v /= 10;
        }
        self.text(buf[i..]);
    }

    fn signed(self: *Writer, value: i32) void {
        if (value < 0) {
            self.text("-");
            self.num(@as(u32, @intCast(-value)));
        } else {
            self.num(@as(u32, @intCast(value)));
        }
    }

    fn ip(self: *Writer, value: [4]u8) void {
        self.num(value[0]);
        self.text(".");
        self.num(value[1]);
        self.text(".");
        self.num(value[2]);
        self.text(".");
        self.num(value[3]);
    }

    fn slice(self: *const Writer) []const u8 {
        return self.out[0..self.pos];
    }
};

fn replyNetwork(app: *const App, endpoint: u32, request_id: u32, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, op: u16, payload: []const u8) i32 {
    return networkRequest(app, endpoint, request_id, state, owner, op, payload) catch |err|
        finishReply(state, app.sys.serviceEndpointReply(endpoint, request_id, network.code(err), ""));
}
fn networkRequest(app: *const App, endpoint: u32, request_id: u32, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, op: u16, payload: []const u8) network.Error!i32 {
    const a = r4os.abi;
    if (state.provider == 0) return error.Backend;
    if (op == a.network_op_info) {
        if (payload.len != 0) return error.Invalid;
        var info: a.NetworkProviderInfo = .{ .provider = state.provider };
        if (network.backendInfo(app.net, a.ipc_channel_net_udp)) |backend| {
            const required = a.network_cap_ipv4 | a.network_cap_udp | a.network_cap_datagram_truncate;
            if (backend.capabilities & required == required and backend.max_send != 0 and backend.max_recv != 0) {
                info.capabilities = required;
                info.max_send = backend.max_send;
                info.max_recv = backend.max_recv;
            }
        }
        if (app.dev) |dev| {
            if (transport.providerInfo(dev, "net.udp")) |backend| {
                const required = a.network_cap_ipv6 | a.network_cap_udp | a.network_cap_datagram_truncate;
                if (backend.capabilities & required == required and backend.max_send != 0 and backend.max_recv != 0) {
                    info.capabilities |= required;
                    if (info.capabilities & a.network_cap_ipv4 != 0) info.capabilities |= a.network_cap_dual_stack;
                    info.max_send = if (info.max_send == 0) backend.max_send else @min(info.max_send, backend.max_send);
                    info.max_recv = @max(info.max_recv, backend.max_recv);
                    info.interface_id = backend.interface_id;
                }
            } else |_| {}
        }
        return finishReply(state, app.sys.serviceEndpointReply(endpoint, request_id, 0, std.mem.asBytes(&info)));
    }
    if (op != a.network_op_bind and op != a.network_op_send and op != a.network_op_recv and op != a.network_op_close) return error.UnsupportedPolicy;
    if (payload.len < @sizeOf(a.NetworkSocketRequest)) return error.Invalid;
    const req = try network.record(a.NetworkSocketRequest, payload[0..@sizeOf(a.NetworkSocketRequest)]);
    if (req.provider != state.provider) return error.ProviderChanged;
    const process = owner;
    if (!validOwner(process)) return error.BadSocket;
    try admitOwner(app, process);
    const data = payload[@sizeOf(a.NetworkSocketRequest)..];
    if (data.len != (if (op == a.network_op_send) req.bytes else @as(u32, 0))) return error.Invalid;
    try network.checkAttempt(app.sys, req.deadline);
    if (op == a.network_op_bind and req.endpoint.address.family == 6) return networkBind6(app, endpoint, request_id, state, process, req);
    try network.policy(req.flags);
    if (op == a.network_op_bind) {
        const ip = try network.ipv4(req.endpoint, false);
        if (!std.mem.allEqual(u8, &ip, 0)) return error.UnsupportedScope;
        if (req.socket != 0 or req.generation != 0 or req.bytes != 0) return error.Invalid;
        const backend = network.backendInfo(app.net, a.ipc_channel_net_udp) orelse return error.Backend;
        const required = a.network_cap_ipv4 | a.network_cap_udp | a.network_cap_datagram_truncate;
        if (backend.capabilities & required != required or backend.max_send == 0 or backend.max_recv == 0) return error.Backend;
        if (state.next_typed_generation == 0) return error.Capacity;
        var free_front = false;
        for (state.handles) |entry| {
            if (!entry.used) {
                free_front = true;
                break;
            }
        }
        if (!free_front) return error.Capacity;
        var bytes: [2]u8 = undefined;
        writeLe16(&bytes, 0, req.endpoint.port);
        const reply = performBind(app, state, owner, a.net_service_op_udp_bind_result, &bytes, backend_result_data[0..]);
        if (reply.result.result != 0 or reply.result.handle == 0) return if (reply.result.result == bind_in_use_result) error.Capacity else error.Backend;
        const lookup = resolveFrontHandle(state, reply.result.handle, owner);
        const generation = takeTypedGeneration(state) orelse return error.Capacity;
        state.handles[lookup.index].typed_generation = generation;
        state.handles[lookup.index].owner = process;
        const out: a.NetworkSocketResult = .{ .provider = state.provider, .socket = reply.result.handle, .generation = generation, .endpoint = req.endpoint, .state = a.network_state_ready };
        if (network.ownerGone(app.sys, process)) {
            state.handles[lookup.index].retiring = true;
            if (closeTypedBackend(app, lookup.entry.backend_handle)) releaseFrontHandleAt(state, lookup.index);
            return error.BadSocket;
        }
        const rc = app.sys.serviceEndpointReply(endpoint, request_id, 0, std.mem.asBytes(&out));
        if (rc != 0) {
            state.lost_bind_replies +%= 1;
            state.handles[lookup.index].retiring = true;
            if (closeTypedBackend(app, lookup.entry.backend_handle)) releaseFrontHandleAt(state, lookup.index);
        }
        return finishReply(state, rc);
    }
    if (req.socket == 0 or req.socket > std.math.maxInt(u32) or req.generation == 0) return error.Invalid;
    var index: ?usize = null;
    for (&state.handles, 0..) |*entry, i| {
        if (entry.used and (!entry.retiring or op == a.network_op_close) and entry.handle == req.socket and entry.typed_generation == req.generation and ownerMatches(entry.owner, process)) {
            index = i;
            break;
        }
    }
    const slot = index orelse return error.BadSocket;
    if (state.handles[slot].v6_provider != 0) {
        if (try networkTransfer6(app, endpoint, request_id, state, slot, op, req, data)) |finished| return finished;
    }
    const entry = state.handles[slot];
    var out: a.NetworkSocketResult = .{ .provider = state.provider, .socket = req.socket, .generation = req.generation, .endpoint = network.v4Endpoint(.{0} ** 4, entry.local_port), .state = a.network_state_ready };
    var input: [4096]u8 = undefined;
    writeLe32(&input, 0, entry.backend_handle);
    var backend_op = a.net_service_op_udp_close_result;
    var size: usize = 4;
    if (op == a.network_op_send) {
        const ip = try network.ipv4(req.endpoint, false);
        if (std.mem.allEqual(u8, &ip, 0)) return error.Invalid;
        if (req.bytes > @min(@min(a.net_service_udp_send_max, 1472), 3968)) return error.Capacity;
        @memcpy(input[4..8], &ip);
        writeLe16(&input, 8, req.endpoint.port);
        @memcpy(input[10..][0..data.len], data);
        size = 10 + data.len;
        backend_op = a.net_service_op_udp_sendto_result;
        out.endpoint = req.endpoint;
    } else {
        if (!std.mem.allEqual(u8, std.mem.asBytes(&req.endpoint), 0)) return error.Invalid;
        if (op == a.network_op_close) {
            if (req.bytes != 0) return error.Invalid;
        } else {
            if (req.bytes > @min(a.net_service_udp_read_max - 4, 4008)) return error.Capacity;
            writeLe16(&input, 4, @intCast(req.bytes));
            size = 6;
            backend_op = a.network_op_recv;
        }
    }
    if (op == a.network_op_close) state.handles[slot].retiring = true;
    const reply = backendResult(app, backend_op, input[0..size], backend_result_data[0..]) orelse return error.Backend;
    if (reply.result.result != 0 and !(op == a.network_op_close and closeAcknowledged(reply.result, entry.backend_handle)))
        return if (reply.result.lifecycle_cause == a.net_service_socket_lifecycle_bad_handle) error.BadSocket else error.Backend;
    var body: []const u8 = "";
    if (op == a.network_op_close) {
        releaseFrontHandleAt(state, slot);
        out.state = a.network_state_local_closed;
    } else if (op == a.network_op_recv) {
        if (reply.result.lifecycle_cause == a.net_service_socket_lifecycle_would_block) out.state = a.network_state_would_block else {
            if (reply.result.bytes > req.bytes or reply.original_bytes < reply.result.bytes or reply.data.len != reply.result.bytes) return error.Backend;
            out.endpoint = network.v4Endpoint(reply.result.source_ip, reply.result.source_port);
            out.bytes = reply.result.bytes;
            out.original_bytes = reply.original_bytes;
            if (out.original_bytes > out.bytes) out.flags |= a.network_flag_truncated;
            body = reply.data;
        }
    } else {
        if (reply.result.bytes > req.bytes) return error.Backend;
        out.bytes = reply.result.bytes;
        out.original_bytes = out.bytes;
    }
    var response: [4096]u8 = undefined;
    @memcpy(response[0..@sizeOf(a.NetworkSocketResult)], std.mem.asBytes(&out));
    @memcpy(response[@sizeOf(a.NetworkSocketResult)..][0..body.len], body);
    return finishReply(state, app.sys.serviceEndpointReply(endpoint, request_id, 0, response[0 .. @sizeOf(a.NetworkSocketResult) + body.len]));
}

fn finishReply(state: *ServiceState, rc: i32) i32 {
    _ = state;
    return if (rc == r4os.abi.service_api_result_not_found) 0 else rc;
}

// Every process-bound UDP front participates, including legacy-only clients.
// With no resources the service sleeps forever; no registry borrow spans I/O.
fn sweepNetworkOwners(app: *const App, state: *ServiceState) void {
    if (frontHandleCount(state) == 0 or app.sys.ticks() < state.typed_sweep_tick) return;
    state.typed_sweep_tick = app.sys.ticks() +| app.sys.ticksFromMilliseconds(1000);
    if (app.dev) |dev| {
        const info = transport.providerInfo(dev, "net.udp") catch null;
        if (info) |backend| {
            if (app.sys.base.generation2) |actual| {
                const id = std.math.cast(u32, actual.raw.instance_id) orelse 0;
                const process = network.owner(app.sys, id) catch null;
                if (process) |own| {
                    var response: [4096]u8 = undefined;
                    _ = transport.broker(app.sys, dev, "net.udp", backend.provider, own, r4os.abi.network_transport_op_tick, .{}, "", &response) catch null;
                }
            }
        }
    }
    for (&state.handles, 0..) |*entry, i| {
        if (!entry.used or !entry.retiring and !network.ownerGone(app.sys, entry.owner)) continue;
        entry.retiring = true;
        if (entry.v6_provider != 0) {
            if (retireNetwork6(app, &state.handles[i])) releaseFrontHandleAt(state, i);
            continue;
        }
        var request: [4]u8 = undefined;
        writeLe32(&request, 0, entry.backend_handle);
        const reply = backendResult(app, r4os.abi.net_service_op_udp_close_result, &request, backend_result_data[0..]) orelse continue;
        // Uncertain transport failure retains this bounded front entry until
        // a later actual owner acknowledgement; it is no retirement proof.
        if (closeAcknowledged(reply.result, entry.backend_handle)) releaseFrontHandleAt(state, i);
    }
}

fn closeTypedBackend(app: *const App, backend_handle: u32) bool {
    var request: [4]u8 = undefined;
    writeLe32(&request, 0, backend_handle);
    const reply = backendResult(app, r4os.abi.net_service_op_udp_close_result, &request, backend_result_data[0..]) orelse return false;
    return closeAcknowledged(reply.result, backend_handle);
}

fn networkSweepDeadline(app: *const App, state: *const ServiceState) ?u64 {
    if (frontHandleCount(state) == 0) return null;
    // A missing logical frequency must not turn owner cleanup into a busy
    // poll loop. Without it, retain resources and check on ordinary requests.
    if (app.sys.ticksFromMilliseconds(1000) == 0) return null;
    return state.typed_sweep_tick;
}

fn networkBind6(app: *const App, endpoint: u32, request_id: u32, state: *ServiceState, owner: r4os.abi.ProgramProcessHandle, req: r4os.abi.NetworkSocketRequest) network.Error!i32 {
    const a = r4os.abi;
    const dev = app.dev orelse return error.UnsupportedFamily;
    if (req.socket != 0 or req.generation != 0 or req.bytes != 0 or !network.endpointValid(req.endpoint)) return error.Invalid;
    if (req.flags != 0 and req.flags != a.network_policy_dual_stack) return error.UnsupportedPolicy;
    if (req.flags != 0 and (!transport.zero(req.endpoint.address) or req.endpoint.address.scope_id != 0)) return error.UnsupportedPolicy;
    if (state.next_typed_generation == 0 or req.endpoint.port != 0 and frontForPort(state, req.endpoint.port) != null) return error.Capacity;
    const info = try transport.providerInfo(dev, "net.udp");
    if (info.capabilities & a.network_cap_ipv6 == 0) return error.UnsupportedFamily;
    const handle = allocateFrontHandle(state, owner, 0, req.endpoint.port) orelse return error.Capacity;
    const lookup = resolveFrontHandle(state, handle, owner);
    const entry = &state.handles[lookup.index];
    entry.typed_generation = takeTypedGeneration(state) orelse return error.Capacity;
    entry.owner = owner;
    var response: [4096]u8 = undefined;
    var backend_request = req;
    backend_request.flags = 0;
    const reply = transport.broker(app.sys, dev, "net.udp", info.provider, owner, a.network_op_bind, backend_request, "", &response) catch |err| {
        releaseFrontHandleAt(state, lookup.index);
        return err;
    };
    if (reply.result.socket == 0 or reply.result.generation == 0 or reply.result.endpoint.address.family != 6) return error.Backend;
    entry.v6_provider = info.provider;
    entry.v6_socket = reply.result.socket;
    entry.v6_generation = reply.result.generation;
    entry.typed_endpoint = reply.result.endpoint;
    entry.local_port = reply.result.endpoint.port;
    if (req.flags == a.network_policy_dual_stack) {
        var bytes: [2]u8 = undefined;
        writeLe16(&bytes, 0, entry.local_port);
        const backend = backendResult(app, a.net_service_op_udp_bind_result, &bytes, backend_result_data[0..]);
        if (backend == null or backend.?.result.result != 0 or backend.?.result.handle == 0) {
            if (retireNetwork6(app, entry)) releaseFrontHandleAt(state, lookup.index);
            return error.Capacity;
        }
        entry.backend_handle = backend.?.result.handle;
        entry.dual_stack = true;
    }
    var out = reply.result;
    out.provider = state.provider;
    out.socket = handle;
    out.generation = entry.typed_generation;
    if (network.ownerGone(app.sys, owner)) {
        if (retireNetwork6(app, entry)) releaseFrontHandleAt(state, lookup.index);
        return error.BadSocket;
    }
    const rc = app.sys.serviceEndpointReply(endpoint, request_id, 0, std.mem.asBytes(&out));
    if (rc != 0) {
        state.lost_bind_replies +%= 1;
        if (retireNetwork6(app, entry)) releaseFrontHandleAt(state, lookup.index);
    }
    return finishReply(state, rc);
}

fn retireNetwork6(app: *const App, entry: *FrontHandle) bool {
    const Backend = struct {
        app: *const App,
        fn close6(self: @This(), value: *const FrontHandle) bool {
            const dev = self.app.dev orelse return false;
            var response: [4096]u8 = undefined;
            const req: r4os.abi.NetworkSocketRequest = .{ .socket = value.v6_socket, .generation = value.v6_generation };
            const reply = transport.broker(self.app.sys, dev, "net.udp", value.v6_provider, value.owner, r4os.abi.network_op_close, req, "", &response) catch |err| {
                // Only this same provider's exact absence is an ACK.
                return err == error.BadSocket;
            };
            return reply.result.socket == value.v6_socket and reply.result.generation == value.v6_generation;
        }
        fn close4(self: @This(), handle: u32) bool {
            return closeTypedBackend(self.app, handle);
        }
    };
    return retireSides(entry, Backend{ .app = app });
}

fn retireSides(entry: *FrontHandle, backend: anytype) bool {
    entry.retiring = true;
    var complete = true;
    if (entry.v6_socket != 0) {
        if (backend.close6(entry)) entry.v6_socket = 0 else complete = false;
    }
    // An uncertain side does not hide the independent side's real ACK.
    if (entry.backend_handle != 0) {
        if (backend.close4(entry.backend_handle)) entry.backend_handle = 0 else complete = false;
    }
    return complete;
}

/// null allows the same explicit dual-stack front to dispatch to its IPv4
/// backend. Each received endpoint retains its observed wire family.
fn networkTransfer6(app: *const App, endpoint: u32, request_id: u32, state: *ServiceState, slot: usize, op: u16, req: r4os.abi.NetworkSocketRequest, data: []const u8) network.Error!?i32 {
    const a = r4os.abi;
    const entry = &state.handles[slot];
    if (op == a.network_op_send and req.endpoint.address.family == 4) {
        if (!entry.dual_stack) return error.UnsupportedFamily;
        return null;
    }
    var out: a.NetworkSocketResult = .{ .provider = state.provider, .socket = entry.handle, .generation = entry.typed_generation, .endpoint = entry.typed_endpoint, .state = a.network_state_ready };
    if (op == a.network_op_close) {
        if (req.bytes != 0 or !std.mem.allEqual(u8, std.mem.asBytes(&req.endpoint), 0)) return error.Invalid;
        if (!retireNetwork6(app, entry)) return error.Backend;
        out.state = a.network_state_local_closed;
        releaseFrontHandleAt(state, slot);
        return finishReply(state, app.sys.serviceEndpointReply(endpoint, request_id, 0, std.mem.asBytes(&out)));
    }
    if (op != a.network_op_send and op != a.network_op_recv) return error.UnsupportedPolicy;
    if (op == a.network_op_recv and !std.mem.allEqual(u8, std.mem.asBytes(&req.endpoint), 0)) return error.Invalid;
    if (req.bytes > (if (op == a.network_op_send) @as(u32, 1232) else 4008)) return if (op == a.network_op_send) error.PacketTooBig else error.Capacity;
    const dev = app.dev orelse return error.UnsupportedFamily;
    var backend_request = req;
    backend_request.socket = entry.v6_socket;
    backend_request.generation = entry.v6_generation;
    var response: [4096]u8 = undefined;
    const reply = transport.broker(app.sys, dev, "net.udp", entry.v6_provider, entry.owner, op, backend_request, data, &response) catch |err| {
        if (err != error.WouldBlock) return err;
        if (op == a.network_op_send) return err;
        if (entry.dual_stack) return null;
        out.state = a.network_state_would_block;
        return finishReply(state, app.sys.serviceEndpointReply(endpoint, request_id, 0, std.mem.asBytes(&out)));
    };
    out = reply.result;
    out.provider = state.provider;
    out.socket = entry.handle;
    out.generation = entry.typed_generation;
    @memcpy(response[0..@sizeOf(a.NetworkSocketResult)], std.mem.asBytes(&out));
    return finishReply(state, app.sys.serviceEndpointReply(endpoint, request_id, 0, response[0 .. @sizeOf(a.NetworkSocketResult) + reply.data.len]));
}

// Stateful simulated backend acknowledgments; the native integration separately
// exercises the installed IPv4/IPv6/dual-stack service and actual process reuse.
fn retirementSelfTest(owner: r4os.abi.ProgramProcessHandle) bool {
    const Backend = struct {
        ack6: bool = false,
        ack4: bool = false,
        fn close6(self: @This(), entry: *const FrontHandle) bool {
            return self.ack6 and entry.v6_provider == 101 and entry.v6_socket == 7 and entry.v6_generation == 9;
        }
        fn close4(self: @This(), handle: u32) bool {
            return self.ack4 and handle == 41;
        }
    };
    const original = FrontHandle{ .used = true, .handle = 0x80000002, .owner = owner, .v6_provider = 101, .v6_socket = 7, .v6_generation = 9, .backend_handle = 41, .dual_stack = true };
    var entry = original;
    if (retireSides(&entry, Backend{}) or !entry.retiring or entry.v6_socket != 7 or entry.backend_handle != 41 or !ownerMatches(entry.owner, owner)) return false;
    if (retireSides(&entry, Backend{ .ack4 = true }) or entry.v6_socket != 7 or entry.backend_handle != 0 or entry.v6_provider != 101 or entry.v6_generation != 9) return false;
    if (!retireSides(&entry, Backend{ .ack6 = true }) or entry.v6_socket != 0 or entry.backend_handle != 0 or entry.handle != original.handle) return false;
    entry = original;
    if (retireSides(&entry, Backend{ .ack6 = true }) or entry.v6_socket != 0 or entry.backend_handle != 41) return false;
    if (!retireSides(&entry, Backend{ .ack4 = true }) or entry.backend_handle != 0) return false;
    return true;
}
