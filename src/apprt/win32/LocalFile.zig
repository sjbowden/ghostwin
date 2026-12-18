//! Opens folders and passive documents that terminal output names.
//!
//! The text is untrusted. Nothing is opened by name alone: the target is
//! opened first, its canonical path is checked, and the handle is held so it
//! cannot be replaced before the shell gets it. Programs, scripts, shortcuts
//! and files on other machines are never opened.
const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../../global.zig");
const hostname = @import("../../os/hostname.zig");
const windows = @import("../../os/windows.zig");
const kernel32 = windows.exp.kernel32;
const kitty_windows = @import("../../terminal/kitty/windows.zig");
const UntrustedUrl = @import("UntrustedUrl.zig");
const Updater = @import("Updater.zig");
const w32 = @import("win32.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const log = std.log.scoped(.win32_local_file);

pub const Target = union(enum) {
    /// A drive path or a path in WSL's own share, with backslashes.
    windows: []const u8,
    /// An absolute Linux path, for `wslpath` to translate.
    wsl: []const u8,
};

/// How a file opens, by its type. Every other type is refused.
const Opening = enum {
    /// Only ever displayed, whatever application opens it.
    direct,
    /// Its application can run formulas or fetch content that the file names.
    confirm,
    /// A folder whose listing makes Explorer read shortcuts or folder settings,
    /// which can point at another machine.
    confirm_folder,
};
const document_types = std.StaticStringMapWithEql(Opening, std.ascii.eqlIgnoreCase).initComptime(.{
    .{ "txt", .direct },   .{ "log", .direct },   .{ "md", .confirm },   .{ "json", .direct },
    .{ "yaml", .direct },  .{ "yml", .direct },   .{ "toml", .direct },  .{ "png", .direct },
    .{ "jpg", .direct },   .{ "jpeg", .direct },  .{ "gif", .direct },   .{ "bmp", .direct },
    .{ "webp", .direct },  .{ "pdf", .confirm },  .{ "csv", .confirm },  .{ "tsv", .confirm },
    .{ "docx", .confirm }, .{ "xlsx", .confirm }, .{ "pptx", .confirm },
});

/// Open `text` if it names a local target, on its own thread because WSL and
/// the shell can be slow. False when it names none, such as a web address.
pub fn open(text: []const u8) bool {
    const alloc = std.heap.smp_allocator;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    if ((parse(arena.allocator(), text) catch return false) == null) return false;

    const owned = alloc.dupe(u8, text) catch return true;
    const thread = std.Thread.spawn(.{}, run, .{ owned, global.environ() }) catch |err| {
        log.warn("cannot open a local file: {}", .{err});
        alloc.free(owned);
        return true;
    };
    thread.detach();
    return true;
}

fn run(text: []const u8, environ: std.process.Environ) void {
    const alloc = std.heap.smp_allocator;
    defer alloc.free(text);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    // Its own instance: the app does not wait for this thread when it exits,
    // so the global one can be gone while WSL still starts.
    var threaded: std.Io.Threaded = .init(alloc, .{ .environ = environ });
    defer threaded.deinit();
    openNow(arena.allocator(), threaded.io(), text) catch |err| log.warn("did not open a local file: {}", .{err});
}

fn openNow(arena: Allocator, io: std.Io, text: []const u8) !void {
    const path = switch (try parse(arena, text) orelse return) {
        .windows => |path| path,
        .wsl => |path| try wslToWindows(arena, io, path),
    };
    const file = try verify(arena, path);
    defer _ = kernel32.CloseHandle(file.handle);

    if (file.opening != .direct) {
        const prompt = try std.mem.concat(arena, u8, &.{
            if (file.opening == .confirm)
                "Open this file in its usual application?\n" ++
                    "It can contain formulas or fetch content from elsewhere. Continue only if you trust it.\n\n"
            else
                "Open this folder in Explorer?\n" ++
                    "It holds shortcuts or folder settings, which can make Explorer contact another computer. Continue only if you trust it.\n\n",
            try std.unicode.utf16LeToUtf8Alloc(arena, file.path),
        });
        const flags = w32.MB_OKCANCEL | w32.MB_ICONWARNING | w32.MB_DEFBUTTON2 | MB_SETFOREGROUND;
        if (w32.MessageBoxW(null, try std.unicode.utf8ToUtf16LeAllocZ(arena, prompt), L("Open file?"), flags) != w32.IDOK) return;
    }

    const com = w32.CoInitializeEx(null, w32.COINIT_APARTMENTTHREADED) >= 0;
    defer if (com) w32.CoUninitialize();
    const verb = if (file.is_dir) L("explore") else L("open");
    if (w32.ShellExecuteW(null, verb, file.path, null, null, w32.SW_SHOW) <= 32) return error.ShellExecuteFailed;
}

/// `wslpath` also follows Linux links, so the result is the real location.
fn wslToWindows(arena: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    var dir: [260:0]u16 = undefined;
    const len = GetSystemDirectoryW(&dir, dir.len);
    if (len == 0 or len >= dir.len) return error.NoSystemDirectory;
    const exe = try std.mem.concat(arena, u8, &.{ try std.unicode.utf16LeToUtf8Alloc(arena, dir[0..len]), "\\wsl.exe" });
    // shortcut: uses the default distro, read the pane's `-d` when someone needs a second one
    const result = try std.process.run(arena, io, .{
        .argv = &.{ exe, "-e", "wslpath", "-w", "--", path },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    if (result.term != .exited or result.term.exited != 0) return error.WslPathFailed;
    const target = try parse(arena, std.mem.trimEnd(u8, result.stdout, "\r\n")) orelse return error.UnsafeTarget;
    return if (target == .windows) target.windows else error.UnsafeTarget;
}

/// The local target that `text` names, or null. Looks at no file.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!?Target {
    var path = text;
    if (std.ascii.startsWithIgnoreCase(text, "file:")) {
        const uri = std.Uri.parse(text) catch return null;
        if (uri.user != null or uri.password != null or uri.port != null or
            uri.query != null or uri.fragment != null) return null;
        path = try uri.path.toRawMaybeAlloc(arena);
        if (uri.host) |component| {
            var buf: [std.Io.net.HostName.max_len]u8 = undefined;
            const host = component.toRaw(&buf) catch return null;
            if (std.ascii.eqlIgnoreCase(host, "wsl.localhost") or std.ascii.eqlIgnoreCase(host, "wsl$")) {
                path = try std.mem.concat(arena, u8, &.{ "\\\\", host, path });
            } else if (host.len > 0 and !(hostname.isLocal(host) catch false)) return null;
        }
        if (path.len >= 4 and path[0] == '/' and path[2] == ':') path = path[1..];
    }

    if (path.len == 0) return null;
    const view = std.unicode.Utf8View.init(path) catch return null;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| if (UntrustedUrl.isInvisible(cp)) return null;

    if (path[0] == '/') {
        if (std.mem.startsWith(u8, path, "//") or std.mem.findAny(u8, path, "\"\\") != null) return null;
        return .{ .wsl = path };
    }

    const result = try arena.dupe(u8, path);
    std.mem.replaceScalar(u8, result, '/', '\\');
    const root = rootLen(result) orelse return null;
    if (result[1] == ':') {
        kitty_windows.checkPath(result) catch return null;
    } else for (result[0..root]) |*c| {
        c.* = std.ascii.toLower(c.*);
    }
    // A ':' here names an alternate stream of the file.
    if (std.mem.findAny(u8, result[root..], ":*?\"<>|") != null) return null;
    var parts = std.mem.splitScalar(u8, result[root..], '\\');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
    return .{ .windows = result };
}

/// The length of `C:\` or `\\wsl.localhost\`, or null for any other root.
fn rootLen(path: []const u8) ?usize {
    if (kitty_windows.isDriveAbsolute(path)) return 3;
    for ([_][]const u8{ "\\\\wsl.localhost\\", "\\\\wsl$\\" }) |share| {
        if (std.ascii.startsWithIgnoreCase(path, share) and
            path.len > share.len and path[share.len] != '\\') return share.len;
    }
    return null;
}

/// How a file with this canonical path opens, or null for a refused type.
fn documentOpening(path: []const u8) ?Opening {
    const name = path[if (std.mem.findScalarLast(u8, path, '\\')) |i| i + 1 else 0..];
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
    return document_types.get(name[dot + 1 ..]);
}

const Verified = struct {
    /// Open without delete sharing, so the file cannot be replaced.
    handle: windows.HANDLE,
    path: [:0]const u16,
    is_dir: bool,
    opening: Opening,
};

/// Whether Explorer, listing this folder, reads files that can name another
/// machine: folder settings, shortcuts and their relatives.
fn hasShellPointers(arena: Allocator, dir: []const u8) !bool {
    const pattern = try std.mem.concat(arena, u8, &.{ dir, if (std.mem.endsWith(u8, dir, "\\")) "*" else "\\*" });
    var data: WIN32_FIND_DATAW = undefined;
    const find = FindFirstFileW(try std.unicode.utf8ToUtf16LeAllocZ(arena, pattern), &data);
    if (find == windows.INVALID_HANDLE_VALUE) return false;
    defer _ = FindClose(find);
    var count: usize = 0;
    while (true) : (count += 1) {
        // shortcut: a huge folder is treated as risky instead of listed in full
        if (count == 10_000) return true;
        var buf: [3 * 260]u8 = undefined;
        const len = std.unicode.wtf16LeToWtf8(&buf, std.mem.sliceTo(&data.name, 0));
        const name = buf[0..len];
        if (std.ascii.eqlIgnoreCase(name, "desktop.ini")) return true;
        for ([_][]const u8{ ".lnk", ".url", ".library-ms", ".searchconnector-ms", ".scf" }) |ext| {
            if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
        }
        if (FindNextFileW(find, &data) == 0) return false;
    }
}

/// Whether `name` is an installed WSL distro. For any other name Windows can
/// look for `\\wsl$` on the network.
fn isDistro(arena: Allocator, name: []const u8) !bool {
    const lxss = "Software\\Microsoft\\Windows\\CurrentVersion\\Lxss";
    var key: w32.HKEY = undefined;
    if (w32.RegOpenKeyExW(w32.HKEY_CURRENT_USER, L(lxss), 0, w32.KEY_READ, &key) != w32.ERROR_SUCCESS) return false;
    defer _ = w32.RegCloseKey(key);
    var index: u32 = 0;
    while (true) : (index += 1) {
        var id: [256:0]u16 = undefined;
        var len: u32 = id.len;
        if (RegEnumKeyExW(key, index, &id, &len, null, null, null, null) != w32.ERROR_SUCCESS) return false;
        const path = try std.mem.concat(arena, u8, &.{ lxss ++ "\\", try std.unicode.utf16LeToUtf8Alloc(arena, id[0..len]) });
        const distro = Updater.registryString(arena, try std.unicode.utf8ToUtf16LeAllocZ(arena, path), L("DistributionName")) orelse continue;
        if (std.ascii.eqlIgnoreCase(distro, name)) return true;
    }
}

/// Open `path`, as `parse` returns it, and check what it really is.
fn verify(arena: Allocator, path: []const u8) !Verified {
    const root = rootLen(path) orelse return error.UnsafeTarget;
    var end = root;
    if (path[1] == ':') {
        const drive = [_:0]u16{ path[0], ':', '\\' };
        switch (GetDriveTypeW(&drive)) {
            DRIVE_REMOVABLE, DRIVE_FIXED, DRIVE_RAMDISK => {},
            else => return error.UnsafeTarget,
        }
    } else {
        // The distro is the share's name, not a file in it.
        const share_end = std.mem.findScalarPos(u8, path, root, '\\') orelse path.len;
        if (!try isDistro(arena, path[root..share_end])) return error.UnsafeTarget;
        end = @min(share_end + 1, path.len);
    }

    // Following a link can contact another machine, so refuse them first.
    while (end < path.len) : (end += 1) {
        end = std.mem.findScalarPos(u8, path, end, '\\') orelse path.len;
        if (path[end - 1] == '\\') continue;
        var data: WIN32_FIND_DATAW = undefined;
        const find = FindFirstFileW(try std.unicode.utf8ToUtf16LeAllocZ(arena, path[0..end]), &data);
        if (find == windows.INVALID_HANDLE_VALUE) return error.FileNotFound;
        _ = FindClose(find);
        if (data.attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 and
            data.reparse_tag & NAME_SURROGATE != 0) return error.UnsafeTarget;
    }

    const handle = kernel32.CreateFileW(
        try std.unicode.utf8ToUtf16LeAllocZ(arena, path),
        windows.GENERIC_READ,
        windows.FILE_SHARE_READ | FILE_SHARE_WRITE,
        null,
        windows.OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) return error.CannotOpen;
    errdefer _ = kernel32.CloseHandle(handle);

    var info: FILE_BASIC_INFO = undefined;
    if (GetFileInformationByHandleEx(handle, 0, &info, @sizeOf(FILE_BASIC_INFO)) == 0) return error.CannotOpen;
    const is_dir = info.attributes & FILE_ATTRIBUTE_DIRECTORY != 0;

    var wide: [32768]u16 = undefined;
    const len = kernel32.GetFinalPathNameByHandleW(handle, &wide, wide.len, 0);
    if (len == 0 or len >= wide.len) return error.CannotOpen;
    const full = try std.unicode.utf16LeToUtf8Alloc(arena, wide[0..len]);
    const final = if (std.mem.cutPrefix(u8, full, "\\\\?\\UNC\\")) |rest|
        try std.mem.concat(arena, u8, &.{ "\\\\", rest })
    else
        std.mem.cutPrefix(u8, full, "\\\\?\\") orelse return error.UnsafeTarget;

    const target = try parse(arena, final) orelse return error.UnsafeTarget;
    if (target != .windows) return error.UnsafeTarget;
    // The shell treats a folder named `x.{CLSID}` as that shell object, also
    // for a file in it.
    if (std.mem.find(u8, final, ".{") != null) return error.UnsafeTarget;
    // The shell drops a trailing dot or space, so it would open another item.
    var names = std.mem.splitScalar(u8, final[rootLen(final).?..], '\\');
    while (names.next()) |name| {
        if (std.mem.endsWith(u8, name, ".") or std.mem.endsWith(u8, name, " ")) return error.UnsafeTarget;
    }
    const opening: Opening = if (!is_dir)
        documentOpening(final) orelse return error.UnsafeTarget
    else if (try hasShellPointers(arena, final)) .confirm_folder else .direct;
    // Without the separator the shell could take a folder `x` for `x.exe`.
    const separator = if (is_dir and !std.mem.endsWith(u8, final, "\\")) "\\" else "";
    return .{
        .handle = handle,
        .path = try std.unicode.utf8ToUtf16LeAllocZ(arena, try std.mem.concat(arena, u8, &.{ target.windows, separator })),
        .is_dir = is_dir,
        .opening = opening,
    };
}

const MB_SETFOREGROUND = 0x00010000;
const DRIVE_REMOVABLE = 2;
const DRIVE_FIXED = 3;
const DRIVE_RAMDISK = 6;
const FILE_SHARE_WRITE = 0x2;
const FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
const FILE_ATTRIBUTE_DIRECTORY = 0x10;
const FILE_ATTRIBUTE_REPARSE_POINT = 0x400;
/// The reparse tag bit of symlinks and junctions. Cloud files lack it.
const NAME_SURROGATE = 0x20000000;

const FILE_BASIC_INFO = extern struct { times: [4]i64, attributes: u32 };
const WIN32_FIND_DATAW = extern struct {
    attributes: u32,
    times: [6]u32,
    size: [2]u32,
    reparse_tag: u32,
    reserved: u32,
    name: [260]u16,
    short_name: [14]u16,
};

extern "advapi32" fn RegEnumKeyExW(w32.HKEY, u32, [*]u16, *u32, ?*u32, ?[*]u16, ?*u32, ?*anyopaque) callconv(.winapi) u32;
extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;
extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn FindFirstFileW([*:0]const u16, *WIN32_FIND_DATAW) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetShortPathNameW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;
extern "kernel32" fn FindNextFileW(windows.HANDLE, *WIN32_FIND_DATAW) callconv(.winapi) i32;
extern "kernel32" fn FindClose(windows.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn GetFileInformationByHandleEx(windows.HANDLE, i32, *anyopaque, u32) callconv(.winapi) i32;

fn expectTarget(expected: ?Target, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualDeep(expected, try parse(arena.allocator(), text));
}

test "local file link names a drive path" {
    try expectTarget(.{ .windows = "C:\\a b\\c.txt" }, "C:\\a b\\c.txt");
    try expectTarget(.{ .windows = "c:\\a\\c.txt" }, "c:/a/c.txt");
    try expectTarget(.{ .windows = "C:\\a b\\c.txt" }, "file:///C:/a%20b/c.txt");
    try expectTarget(.{ .windows = "C:\\a" }, "FILE://localhost/C:/a");
}

test "local file link names a WSL path" {
    try expectTarget(.{ .wsl = "/home/me/a b" }, "/home/me/a b");
    try expectTarget(.{ .wsl = "/home/me/a b" }, "file:///home/me/a%20b");
    try expectTarget(.{ .windows = "\\\\wsl.localhost\\Ubuntu\\home" }, "\\\\wsl.localhost\\Ubuntu\\home");
    try expectTarget(.{ .windows = "\\\\wsl$\\Ubuntu\\home" }, "\\\\WSL$\\Ubuntu\\home");
    try expectTarget(.{ .windows = "\\\\wsl.localhost\\Ubuntu\\home" }, "file://wsl.localhost/Ubuntu/home");
}

test "local file link refuses other machines, devices, streams and malformed text" {
    for ([_][]const u8{
        "",                      "a.txt",                   "..\\a.txt",                    "C:a.txt",
        "\\\\server\\s\\a.txt",  "//server/s/a.txt",        "\\/server/s/a.txt",            "/\\server\\s\\a.txt",
        "file://server/s/a.txt", "file:////server/s/a.txt", "file:///%5C%5Cserver/s/a.txt", "file://u@localhost/C:/a",
        "\\\\?\\C:\\a.txt",      "\\\\.\\C:\\a.txt",        "\\??\\C:\\a.txt",              "\\\\wsl.localhost.evil\\s\\a",
        "\\\\wsl.localhost",     "\\\\wsl.localhost\\",     "\\\\wsl.localhost\\..\\s\\a",  "C:\\a\\..\\b.txt",
        "C:\\a.txt:run.exe",     "C:\\a.txt::$DATA",        "file:///C:/a.txt%3Arun.exe",   "C:\\a*.txt",
        "C:\\a?.txt",            "C:\\a\"b.txt",            "C:\\a\nb",                     "C:\\a\x00b",
        "file:///C:/a%00.txt",   "file:///C:/a%0A.txt",     "C:\\a\xff",                    "file:///C:/a%FF",
        "C:\\a\u{202E}txt.exe",  "/home/a\"b",              "/home/a\\b",                   "/home/a\nb",
        "file:///C:/a?x",        "file:///C:/a#x",          "https://example.com/a.txt",    "C:\\NUL",
    }) |text| {
        errdefer std.debug.print("accepted: {s}\n", .{text});
        try expectTarget(null, text);
    }
}

test "local file link opens documents but nothing that can run" {
    for ([_][]const u8{ "C:\\a.txt", "C:\\a.PNG", "C:\\x.exe\\a.png", "\\\\wsl.localhost\\U\\a.log" }) |path| {
        try std.testing.expectEqual(Opening.direct, documentOpening(path));
    }
    for ([_][]const u8{ "C:\\a.md", "C:\\a.PDF", "C:\\a.csv", "C:\\a.txt.docx", "C:\\a.xlsx" }) |path| {
        try std.testing.expectEqual(Opening.confirm, documentOpening(path));
    }
    for ([_][]const u8{
        "C:\\a.exe",    "C:\\a.txt.cmd", "C:\\a.lnk", "C:\\a.url", "C:\\a.py",   "C:\\a.js",   "C:\\a.ps1", "C:\\a.docm",
        "C:\\a.doc",    "C:\\a.html",    "C:\\a.svg", "C:\\a",     "C:\\a.txt.", "C:\\a.txt ", "C:\\a.hta", "C:\\a.msi",
        "C:\\x.txt\\a", "C:\\a.scf",
    }) |path| {
        errdefer std.debug.print("accepted: {s}\n", .{path});
        try std.testing.expectEqual(null, documentOpening(path));
    }
}

test "local file link checks the real file" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "folder", "shortcuts", "settings", "x.{20D04FE0-3AEA-1069-A2D8-08002B30309D}" }) |name| {
        try tmp.dir.createDir(io, name, .default_dir);
    }
    for ([_][]const u8{ "a.txt", "a.cmd", "folder/b.txt", "shortcuts/a.LNK", "settings/desktop.ini", "x.{20D04FE0-3AEA-1069-A2D8-08002B30309D}/b.txt" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const junction = try std.mem.concat(arena, u8, &.{ root, "\\junction" });
    const made = try std.process.run(arena, io, .{ .argv = &.{ "cmd.exe", "/c", "mklink", "/J", junction, try std.mem.concat(arena, u8, &.{ root, "\\folder" }) } });
    try testing.expect(made.term == .exited and made.term.exited == 0);

    for ([_]struct { []const u8, anyerror!Opening }{
        .{ "folder", .direct },
        .{ "shortcuts", .confirm_folder },
        .{ "settings\\", .confirm_folder },
        .{ "x.{20D04FE0-3AEA-1069-A2D8-08002B30309D}\\b.txt", error.UnsafeTarget },
        .{ "folder\\", .direct },
        .{ "a.txt", .direct },
        .{ "folder\\b.txt", .direct },
        .{ "a.cmd", error.UnsafeTarget },
        .{ "junction", error.UnsafeTarget },
        .{ "junction\\b.txt", error.UnsafeTarget },
        .{ "missing.txt", error.FileNotFound },
        // Windows drops the trailing dot, so this is the script.
        .{ "a.cmd.", error.UnsafeTarget },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case[0]});
        const path = try std.mem.concat(arena, u8, &.{ root, "\\", case[0] });
        if (case[1]) |opening| {
            const file = try verify(arena, path);
            defer _ = kernel32.CloseHandle(file.handle);
            const is_dir = !std.mem.endsWith(u8, case[0], ".txt");
            try testing.expectEqual(opening, file.opening);
            try testing.expectEqual(is_dir, file.is_dir);
            try testing.expectEqual(is_dir, file.path[file.path.len - 1] == '\\');
            if (!is_dir) try testing.expect(std.meta.isError(tmp.dir.deleteFile(io, case[0])));
        } else |err| try testing.expectError(err, verify(arena, path));
    }
    // `\\?\` keeps a trailing dot, as WSL would; the short name reaches it.
    const dotted = try std.unicode.utf8ToUtf16LeAllocZ(arena, try std.mem.concat(arena, u8, &.{ "\\\\?\\", root, "\\a long dotted name." }));
    try testing.expect(CreateDirectoryW(dotted, null) != 0);
    var short: [1024]u16 = undefined;
    const short_len = GetShortPathNameW(dotted, &short, short.len);
    try testing.expect(short_len > 0 and short_len < short.len);
    const short_path = try std.unicode.utf16LeToUtf8Alloc(arena, short[4..short_len]);
    // shortcut: skipped where the volume makes no 8.3 names
    if (std.mem.findScalar(u8, short_path[std.mem.findScalarLast(u8, short_path, '\\').?..], '~') != null) {
        try tmp.dir.writeFile(io, .{ .sub_path = "a long dotted name./b.txt", .data = "x" });
        try testing.expectError(error.UnsafeTarget, verify(arena, try std.mem.concat(arena, u8, &.{ short_path, "\\b.txt" })));
    }
}

test "local file link asks no network for an unknown WSL distro" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "\\\\wsl$\\no such distro\\a.txt", "\\\\wsl.localhost\\no such distro" }) |path| {
        try std.testing.expectError(error.UnsafeTarget, verify(arena.allocator(), path));
    }
}
