//! The console launcher, installed as `ghostwin.com` beside `ghostwin.exe`.
//!
//! `ghostwin.exe` is a GUI-subsystem program so that starting it from a
//! shortcut opens no console window. A shell decides from that same header
//! field whether to wait for a program: cmd and PowerShell return to the
//! prompt at once, and a CLI action such as `+list-themes` then shares the
//! keyboard with the shell. Nothing inside the executable can change that.
//!
//! This program is a console-subsystem one, which a shell waits for. It
//! starts the `.exe` that shares its name with the same command line. When
//! the command line names a CLI action it waits and exits with the action's
//! exit code; otherwise the window it started keeps running and the prompt
//! returns. A shell finds it for the bare name `ghostwin` because `.COM`
//! comes before `.EXE` in `PATHEXT`.
const std = @import("std");
const action = @import("../../cli/action.zig");
const Action = @import("../../cli/ghostty.zig").Action;

pub fn main(minimal: std.process.Init.Minimal) void {
    const wait = wait: {
        var iter = minimal.args.iterateAllocator(std.heap.page_allocator) catch
            fail("out of memory", 0);
        defer iter.deinit();
        // The executable's own first argument is its full path, which
        // never names an action.
        _ = iter.skip();
        break :wait runsAction(&iter);
    };

    const S = struct {
        var path: [max_path]u16 = undefined;
        var exe: [max_path]u16 = undefined;
        var command_line: [2 * max_path + 3]u16 = undefined;
    };
    const path_len = kernel32.GetModuleFileNameW(null, &S.path, S.path.len);
    if (path_len == 0 or path_len >= S.path.len) fail("could not find its own path", kernel32.GetLastError());
    const exe = siblingExe(S.exe[0 .. S.exe.len - 1], S.path[0..path_len]) orelse
        fail("has no extension to replace with .exe", 0);
    S.exe[exe.len] = 0;

    // Quoted program name, then the caller's arguments exactly as typed.
    const tail = commandTail(std.mem.span(kernel32.GetCommandLineW()));
    if (tail.len > max_path) fail("command line is too long", 0);
    var len: usize = 0;
    S.command_line[len] = '"';
    len += 1;
    @memcpy(S.command_line[len..][0..exe.len], exe);
    len += exe.len;
    S.command_line[len] = '"';
    len += 1;
    @memcpy(S.command_line[len..][0..tail.len], tail);
    len += tail.len;
    S.command_line[len] = 0;

    // Ctrl+C reaches every program of the console. The action decides what
    // it means; this program must outlive it to report its exit code.
    if (wait) _ = kernel32.SetConsoleCtrlHandler(&ignoreInterrupt, 1);

    // Handles are inherited so that pipes and files the shell supplied for
    // the standard streams reach the executable, as when it is run directly.
    var startup: STARTUPINFOW = std.mem.zeroes(STARTUPINFOW);
    startup.cb = @sizeOf(STARTUPINFOW);
    var process: PROCESS_INFORMATION = undefined;
    if (kernel32.CreateProcessW(
        @ptrCast(S.exe[0..exe.len :0]),
        @ptrCast(S.command_line[0..len :0]),
        null,
        null,
        1,
        0,
        null,
        null,
        &startup,
        &process,
    ) == 0) fail("could not start the executable beside it", kernel32.GetLastError());
    _ = kernel32.CloseHandle(process.hThread);
    if (!wait) kernel32.ExitProcess(0);

    _ = kernel32.WaitForSingleObject(process.hProcess, infinite);
    var code: u32 = 1;
    _ = kernel32.GetExitCodeProcess(process.hProcess, &code);
    kernel32.ExitProcess(code);
}

/// The longest path and the longest command line Windows accepts, in
/// UTF-16 code units with the terminator.
const max_path = 32768;
const infinite: u32 = 0xffffffff;

/// What a shell reports when it cannot run a command.
const exit_cannot_start = 127;

const STARTUPINFOW = extern struct {
    cb: u32,
    lpReserved: ?[*:0]u16,
    lpDesktop: ?[*:0]u16,
    lpTitle: ?[*:0]u16,
    dwX: u32,
    dwY: u32,
    dwXSize: u32,
    dwYSize: u32,
    dwXCountChars: u32,
    dwYCountChars: u32,
    dwFillAttribute: u32,
    dwFlags: u32,
    wShowWindow: u16,
    cbReserved2: u16,
    lpReserved2: ?*u8,
    hStdInput: ?*anyopaque,
    hStdOutput: ?*anyopaque,
    hStdError: ?*anyopaque,
};

const PROCESS_INFORMATION = extern struct {
    hProcess: *anyopaque,
    hThread: *anyopaque,
    dwProcessId: u32,
    dwThreadId: u32,
};

const kernel32 = struct {
    extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
    extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, len: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: ?*const fn (u32) callconv(.winapi) i32,
        add: i32,
    ) callconv(.winapi) i32;
    extern "kernel32" fn CreateProcessW(
        application: ?[*:0]const u16,
        command_line: ?[*:0]u16,
        process_attributes: ?*anyopaque,
        thread_attributes: ?*anyopaque,
        inherit_handles: i32,
        creation_flags: u32,
        environment: ?*anyopaque,
        current_directory: ?[*:0]const u16,
        startup_info: *STARTUPINFOW,
        process_information: *PROCESS_INFORMATION,
    ) callconv(.winapi) i32;
    extern "kernel32" fn WaitForSingleObject(handle: *anyopaque, milliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(process: *anyopaque, code: *u32) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(handle: *anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetStdHandle(id: i32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn WriteFile(
        file: *anyopaque,
        bytes: [*]const u8,
        len: u32,
        written: ?*u32,
        overlapped: ?*anyopaque,
    ) callconv(.winapi) i32;
    extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;
};

/// Ctrl+C and Ctrl+Break are the action's to handle. Closing the console,
/// logging off and shutting down keep their default, which ends this program.
fn ignoreInterrupt(event: u32) callconv(.winapi) i32 {
    return @intFromBool(event <= 1);
}

fn fail(comptime message: []const u8, code: u32) noreturn {
    var buf: [128]u8 = undefined;
    const text = if (code == 0)
        "ghostwin: the launcher " ++ message ++ "\r\n"
    else
        std.fmt.bufPrint(&buf, "ghostwin: the launcher " ++ message ++ " (Windows error {d})\r\n", .{code}) catch
            "ghostwin: the launcher " ++ message ++ "\r\n";
    // STD_ERROR_HANDLE
    if (kernel32.GetStdHandle(-12)) |stderr|
        _ = kernel32.WriteFile(stderr, text.ptr, @intCast(text.len), null, null);
    kernel32.ExitProcess(exit_cannot_start);
}

/// True when the executable will run a CLI action for these arguments, or
/// reject them as one, and so prints to the console and exits. `iter` yields
/// the arguments after the program name.
pub fn runsAction(iter: anytype) bool {
    const detected = action.detectIter(Action, iter) catch return true;
    return detected != null;
}

/// Everything after the program name of a Windows command line, with its
/// leading whitespace, to pass on unchanged. The program name ends at the
/// closing quote when it starts with one and at the first blank otherwise;
/// backslashes do not escape in it.
pub fn commandTail(command_line: []const u16) []const u16 {
    if (command_line.len == 0) return command_line;
    if (command_line[0] == '"') {
        const close = std.mem.indexOfScalarPos(u16, command_line, 1, '"') orelse
            return command_line[command_line.len..];
        return command_line[close + 1 ..];
    }
    const end = std.mem.indexOfAny(u16, command_line, &.{ ' ', '\t' }) orelse command_line.len;
    return command_line[end..];
}

/// Writes `self_path` with its extension replaced by `.exe` into `buf`.
/// Null when the path has no extension or does not fit.
pub fn siblingExe(buf: []u16, self_path: []const u16) ?[]u16 {
    const dot = std.mem.lastIndexOfScalar(u16, self_path, '.') orelse return null;
    if (std.mem.indexOfAnyPos(u16, self_path, dot, &.{ '\\', '/' }) != null) return null;
    const extension = L(".exe");
    const len = dot + extension.len;
    if (len > buf.len) return null;
    @memcpy(buf[0..dot], self_path[0..dot]);
    @memcpy(buf[dot..len], extension);
    return buf[0..len];
}

const L = std.unicode.utf8ToUtf16LeStringLiteral;

fn testRunsAction(line: []const u8) !bool {
    var iter = try std.process.Args.IteratorGeneral(.{}).init(std.testing.allocator, line);
    defer iter.deinit();
    return runsAction(&iter);
}

test "runsAction follows the executable's own detection" {
    const testing = std.testing;
    try testing.expect(try testRunsAction("+list-themes"));
    try testing.expect(try testRunsAction("--theme=foo +show-config"));
    try testing.expect(try testRunsAction("--version"));
    try testing.expect(try testRunsAction("--help"));
    try testing.expect(try testRunsAction("-h"));
    // The executable reports these as errors and exits.
    try testing.expect(try testRunsAction("+bogus"));
    try testing.expect(try testRunsAction("+version +help"));

    try testing.expect(!try testRunsAction(""));
    try testing.expect(!try testRunsAction("--working-directory=C:\\+x"));
    try testing.expect(!try testRunsAction("--title=a+b"));
    // What follows -e is the command to run in the new window.
    try testing.expect(!try testRunsAction("-e ghostwin +list-themes"));
}

test "commandTail skips the program name" {
    const testing = std.testing;
    try testing.expectEqualSlices(u16, L(" +list-themes --plain"), commandTail(L("ghostwin +list-themes --plain")));
    try testing.expectEqualSlices(u16, L(" +version"), commandTail(L("\"C:\\Program Files\\GhostWin\\ghostwin.com\" +version")));
    try testing.expectEqualSlices(u16, L("\t--title=\"a b\""), commandTail(L("ghostwin\t--title=\"a b\"")));
    try testing.expectEqualSlices(u16, L(""), commandTail(L("ghostwin")));
    try testing.expectEqualSlices(u16, L(""), commandTail(L("\"C:\\a b\\ghostwin.com\"")));
    // A quote that never closes takes the rest of the line.
    try testing.expectEqualSlices(u16, L(""), commandTail(L("\"C:\\a b\\ghostwin.com +version")));
    try testing.expectEqualSlices(u16, L(""), commandTail(L("")));
}

test "siblingExe replaces the extension" {
    const testing = std.testing;
    var buf: [64]u16 = undefined;
    try testing.expectEqualSlices(u16, L("C:\\Apps\\ghostwin.exe"), siblingExe(&buf, L("C:\\Apps\\ghostwin.com")).?);
    try testing.expectEqualSlices(u16, L("C:\\a.b\\ghostty-test.exe"), siblingExe(&buf, L("C:\\a.b\\ghostty-test.COM")).?);
    // The dot of a directory name is not an extension.
    try testing.expect(siblingExe(&buf, L("C:\\a.b\\ghostwin")) == null);
    var small: [8]u16 = undefined;
    try testing.expect(siblingExe(&small, L("C:\\Apps\\ghostwin.com")) == null);
}
