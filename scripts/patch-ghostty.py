"""Small, version-pinned ABI extension: an atomic child identity, not a PTY fork."""
from pathlib import Path
import sys
root = Path(sys.argv[1])


def patch(file, marker, *replacements):
    """Apply once; a missing or ambiguous anchor must stop the build, not skip the patch."""
    p = root / file
    s = p.read_text()
    if marker in s:
        return
    for old, new in replacements:
        if s.count(old) != 1:
            sys.exit(f'{file}: patch "{marker}" expected 1 anchor, found {s.count(old)}: {old.strip().splitlines()[0]}')
        s = s.replace(old, new)
    p.write_text(s)


patch('src/termio/Exec.zig', 'highostty_pid',
    ('    process: ?Process = null,', '    process: ?Process = null,\n    highostty_pid: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),'),
    ('        self.process = .{ .fork_exec = cmd };', '        self.process = .{ .fork_exec = cmd };\n        self.highostty_pid.store(@intCast(cmd.pid.?), .release);'),
)

anchor = '    /// Returns true if the surface needs to confirm quitting.'
patch('src/apprt/embedded.zig', 'highostty_surface_pid', (anchor, '''    export fn highostty_surface_pid(surface: *Surface) i32 {
        return surface.core_surface.io.backend.exec.subprocess.highostty_pid.load(.acquire);
    }

''' + anchor))

anchor = '    // macOS only artifacts.'
patch('build.zig', 'highostty universal macOS library', (anchor, '''    // highostty universal macOS library
    if (config.target.result.os.tag == .macos) {
        const hg = try buildpkg.GhosttyLib.initMacOSUniversal(b, &deps);
        hg.install("libghostty.a");
        hg.installHeader();
        resources.install();
    }

''' + anchor))

# A shell that ignores SIGHUP must not hang surface teardown indefinitely.
patch('src/termio/Exec.zig', 'highostty close escalation', (
    '        while (true) {\n            switch (posix.errno(c.killpg(pgid, c.SIGHUP))) {',
    '        // highostty close escalation\n        var attempts: usize = 0;\n        while (true) {\n            attempts += 1;\n            switch (posix.errno(c.killpg(pgid, if (attempts > 25) c.SIGKILL else c.SIGHUP))) {',
))

# The main thread joins a closing surface's threads and cannot drain the app-wide
# mailbox meanwhile, so a producer blocked on a full mailbox would never exit.
# Patched at the mailbox because the IO thread (child_exited) can block too.
patch('src/Surface.zig', 'highostty_closing',
    ('/// Allocator\nalloc: Allocator,\n', '''/// Set before joining our threads; see apprt.surface.Mailbox.push.
highostty_closing: std.atomic.Value(bool) = .init(false),

/// Allocator
alloc: Allocator,
'''),
    ('    // Stop search thread\n', '    self.highostty_closing.store(true, .release);\n\n    // Stop search thread\n'),
)
patch('src/apprt/surface.zig', 'highostty_closing', ('''        // Surface message sending is actually implemented on the app
        // thread, so we have to rewrap the message with our surface
        // pointer and send it to the app thread.
        return self.app.push(.{
            .surface_message = .{
                .surface = self.surface,
                .message = msg,
            },
        }, timeout);
''', '''        // Surface message sending is actually implemented on the app
        // thread, so we have to rewrap the message with our surface
        // pointer and send it to the app thread.
        const wrapped: App.Message = .{
            .surface_message = .{
                .surface = self.surface,
                .message = msg,
            },
        };
        if (timeout != .forever) return self.app.push(wrapped, timeout);

        // Wait for space until the surface starts closing. Push to the queue
        // directly so that failed attempts don't wake up the app loop.
        while (!self.surface.highostty_closing.load(.acquire)) {
            const size = self.app.mailbox.push(global.io(), wrapped, .{ .ns = 10 * std.time.ns_per_ms });
            if (size > 0) {
                self.app.rt_app.wakeup();
                return size;
            }
        }

        // Dropped: nobody will receive the message, so free what it owns.
        switch (msg) {
            .pwd_change => |req| req.deinit(),
            .clipboard_write => |v| v.req.deinit(),
            .kitty_clipboard_read => |req| req.destroy(),
            .kitty_clipboard_write => |req| req.destroy(),
            else => {},
        }
        return 0;
'''),
    ('const build_config = @import("../build_config.zig");\n', 'const build_config = @import("../build_config.zig");\nconst global = @import("../global.zig");\n'),
)

# Compile the unchanged Metal shader source using the macOS runtime compiler.
# Xcode 27 distributes its offline Metal tools separately; no system SDK is edited.
patch('src/build/SharedDeps.zig', 'highostty runtime Metal compilation', ('''        const metallib = self.metallib.?;
        metallib.output.addStepDependencies(&step.step);
        step.root_module.addAnonymousImport("ghostty_metallib", .{
            .root_source_file = metallib.output,
        });''', '''        // highostty runtime Metal compilation
        step.root_module.addAnonymousImport("ghostty_metallib", .{
            .root_source_file = b.path("src/renderer/shaders/shaders.metal"),
        });'''))
patch('src/renderer/metal/shaders.zig', 'highostty runtime shader source', ('''    const data = try macos.dispatch.Data.create(
        @embedFile("ghostty_metallib"),
        macos.dispatch.queue.getMain(),
        macos.dispatch.Data.DESTRUCTOR_DEFAULT,
    );
    defer data.release();

    var err: ?*anyopaque = null;
    const library = device.msgSend(
        objc.Object,
        objc.sel("newLibraryWithData:error:"),
        .{
            data,
            &err,
        },
    );
''', '''    // highostty runtime shader source
    const source = try macos.foundation.String.createWithBytes(
        @embedFile("ghostty_metallib"), .utf8, false,
    );
    defer source.release();
    var err: ?*anyopaque = null;
    const library = device.msgSend(
        objc.Object,
        objc.sel("newLibraryWithSource:options:error:"),
        .{ source, @as(?*anyopaque, null), &err },
    );
'''))
