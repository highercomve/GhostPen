//! Private supervisor mode for the processes GhostPen launches.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const flag = "--child-guard";
pub var exe: ?[]const u8 = null;
/// Every package ships the CLI beside the app. It runs the same guard
/// without loading the desktop, media and GPU libraries into each process.
pub fn configure(io: std.Io, arena: std.mem.Allocator, app_exe: ?[]const u8) void {
    exe = app_exe;
    const path = app_exe orelse return;
    const dir = std.fs.path.dirname(path) orelse return;
    const name = if (builtin.os.tag == .windows) "ghostpen-cli.exe" else "ghostpen-cli";
    const cli = std.fs.path.join(arena, &.{ dir, name }) catch return;
    std.Io.Dir.cwd().access(io, cli, .{ .execute = builtin.os.tag != .windows }) catch return;
    exe = cli;
}

const exit_usage = 125;
const exit_parent_gone = 126;
const exit_not_started = 127;
const grace_ms = 900;
const cleanup_poll_ms = 20;

pub fn main(io: std.Io, args: []const []const u8) u8 {
    if (args.len < 3 or !std.mem.eql(u8, args[1], "--")) return exit_usage;
    const parent = std.fmt.parseInt(u32, args[0], 10) catch return exit_usage;
    if (parent <= 1) return exit_usage;
    return if (builtin.os.tag == .windows) win.run(io, @intCast(parent), args[2..]) else supervise(io, std.math.cast(i32, parent) orelse return exit_usage, args[2..]);
}

pub fn parentId() u32 {
    return if (builtin.os.tag == .windows) win.GetCurrentProcessId() else @intCast(std.c.getpid());
}

var stopping: std.atomic.Value(bool) = .init(false);

fn onStop(_: std.posix.SIG) callconv(.c) void {
    stopping.store(true, .monotonic);
}

fn onParentSignal(_: std.posix.SIG) callconv(.c) void {
    // Linux delivers this when the spawning thread exits too. getppid()
    // distinguishes that case from exit of the entire GhostPen process.
}

fn supervise(io: std.Io, parent: i32, argv: []const []const u8) u8 {
    const term_action: std.posix.Sigaction = .{ .handler = .{ .handler = onStop }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.TERM, &term_action, null);
    if (builtin.os.tag == .linux) {
        const parent_action: std.posix.Sigaction = .{ .handler = .{ .handler = onParentSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.USR1, &parent_action, null);
        if (linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.USR1), 0, 0, 0)) != .SUCCESS) return exit_not_started;
        if (linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0)) != .SUCCESS) return exit_not_started;
    }
    if (std.c.getppid() != parent) return exit_parent_gone;
    const child = std.process.spawn(io, .{ .argv = argv, .pgid = 0 }) catch |err| {
        std.debug.print("ghostpen {s}: cannot run {s}: {s}\n", .{ flag, argv[0], @errorName(err) });
        return exit_not_started;
    };
    const pid = child.id.?;
    const poll_ms = if (builtin.os.tag == .linux) 25 else 250;
    while (!stopping.load(.monotonic) and std.c.getppid() == parent and !exited(pid)) {
        io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
    }
    cleanTree(io, pid);
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {
        if (std.c._errno().* != @intFromEnum(std.posix.E.INTR)) return exit_not_started;
    }
    const raw: u32 = @bitCast(status);
    const code = if (std.c.W.IFEXITED(raw)) std.c.W.EXITSTATUS(raw) else 128 + @intFromEnum(std.c.W.TERMSIG(raw));
    return @intCast(code);
}

extern "c" fn waitid(id_type: c_int, id: std.posix.pid_t, info: *std.c.siginfo_t, options: c_int) c_int;

fn exited(pid: std.posix.pid_t) bool {
    // Keep the group leader waitable until cleanup, reserving its PID.
    var info: std.c.siginfo_t = std.mem.zeroes(std.c.siginfo_t);
    if (builtin.os.tag == .linux) {
        const result = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOWAIT | linux.W.NOHANG, null);
        if (linux.errno(result) != .SUCCESS) return false;
    } else {
        // Darwin's P_PID, WEXITED, WNOWAIT and WNOHANG.
        if (waitid(1, pid, &info, 0x04 | 0x20 | 0x01) != 0) return false;
    }
    return info.code != 0;
}

fn cleanTree(io: std.Io, pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .TERM) catch {};
    const start = std.Io.Clock.awake.now(io);
    while (true) {
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        const hard = elapsed >= grace_ms;
        if (hard) std.posix.kill(-pid, .KILL) catch {};
        const leader_exited = exited(pid);
        if (builtin.os.tag == .linux) {
            if (!cleanAdopted(io, pid, if (hard) .KILL else .TERM) and leader_exited) return;
        } else if (leader_exited and (hard or !darwinGroupHasOthers(pid))) return;
        if (elapsed >= grace_ms + 350) return;
        io.sleep(.fromMilliseconds(cleanup_poll_ms), .awake) catch {};
    }
}

extern "c" fn proc_listpids(kind: u32, filter: u32, buffer: *anyopaque, size: c_int) c_int;

fn darwinGroupHasOthers(leader: std.posix.pid_t) bool {
    var members: [4]std.posix.pid_t = undefined;
    const proc_pgrp_only = 2;
    const bytes = proc_listpids(proc_pgrp_only, @intCast(leader), &members, @sizeOf(@TypeOf(members)));
    if (bytes < 0) return true;
    for (members[0..@min(members.len, @as(usize, @intCast(bytes)) / @sizeOf(std.posix.pid_t))]) |pid| {
        if (pid > 1 and pid != leader) return true;
    }
    return false;
}

fn cleanAdopted(io: std.Io, leader: std.posix.pid_t, sig: std.posix.SIG) bool {
    // Only the subreaper's own direct children. A child remains waitable
    // until this thread reaps it, so its PID cannot be recycled here.
    var buf: [32 * 1024]u8 = undefined;
    const children = std.Io.Dir.cwd().readFile(io, "/proc/thread-self/children", &buf) catch return true;
    var it = std.mem.tokenizeAny(u8, children, " \n");
    var remaining = false;
    while (it.next()) |word| {
        const pid = std.fmt.parseInt(std.posix.pid_t, word, 10) catch continue;
        if (pid <= 1 or pid == leader) continue;
        if (std.c.waitpid(pid, null, std.c.W.NOHANG) == pid) {
            // A reaped child may have adopted descendants of its own.
            remaining = true;
            continue;
        }
        remaining = true;
        std.posix.kill(pid, sig) catch {};
    }
    return remaining;
}

const win = struct {
    const windows = std.os.windows;
    const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
        PerProcessUserTimeLimit: i64 = 0,
        PerJobUserTimeLimit: i64 = 0,
        LimitFlags: u32 = 0,
        MinimumWorkingSetSize: usize = 0,
        MaximumWorkingSetSize: usize = 0,
        ActiveProcessLimit: u32 = 0,
        Affinity: usize = 0,
        PriorityClass: u32 = 0,
        SchedulingClass: u32 = 0,
    };
    const IO_COUNTERS = extern struct { counts: [6]u64 = @splat(0) };
    const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
        IoInfo: IO_COUNTERS = .{},
        ProcessMemoryLimit: usize = 0,
        JobMemoryLimit: usize = 0,
        PeakProcessMemoryUsed: usize = 0,
        PeakJobMemoryUsed: usize = 0,
    };
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x2000;
    const JobObjectExtendedLimitInformation: c_int = 9;

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) windows.BOOL;

    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn OpenProcess(access: u32, inherit: windows.BOOL, pid: u32) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn WaitForMultipleObjects(count: u32, handles: [*]const windows.HANDLE, all: windows.BOOL, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, ms: u32) callconv(.winapi) u32;

    fn run(io: std.Io, parent_pid: u32, argv: []const []const u8) u8 {
        const parent = OpenProcess(0x00100000, .FALSE, parent_pid) orelse return exit_parent_gone;
        defer _ = windows.ntdll.NtClose(parent);
        if (WaitForSingleObject(parent, 0) != 258) return exit_parent_gone;
        const job = CreateJobObjectW(null, null) orelse return exit_not_started;
        const limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{ .BasicLimitInformation = .{ .LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE } };
        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)).toBool() or
            !AssignProcessToJobObject(job, windows.GetCurrentProcess()).toBool())
        {
            _ = windows.ntdll.NtClose(job);
            return exit_not_started;
        }
        // The non-inheritable handle stays open until supervisor exit.
        // Windows enrolls each descendant in the job before it executes.
        var child = std.process.spawn(io, .{ .argv = argv, .create_no_window = true }) catch return exit_not_started;
        const handles = [_]windows.HANDLE{ parent, child.id.? };
        if (WaitForMultipleObjects(handles.len, &handles, .FALSE, 0xffffffff) != 1) return exit_parent_gone;
        const term = child.wait(io) catch return exit_not_started;
        return if (term == .exited) term.exited else exit_not_started;
    }
};

pub fn hasExited(id: std.process.Child.Id) bool {
    return if (builtin.os.tag == .windows) win.WaitForSingleObject(id, 0) == 0 else exited(id);
}
