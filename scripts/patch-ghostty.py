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

# OSC 7501 (Program Status Protocol): the engine parses it but drops the result.
# Reports reach the host as the validated body text. The body "prompt" is ours: a
# shell prompt appeared after a report. It can't clash, since a report needs "state=".
patch('src/apprt/surface.zig', 'program_status: WriteReq',
    ('    pwd_change: WriteReq,\n', '''    pwd_change: WriteReq,

    /// An OSC 7501 report body, or "prompt"; see StreamHandler.programStatus.
    program_status: WriteReq,
'''),
    # Added by the highostty_closing patch above.
    ('            .pwd_change => |req| req.deinit(),\n', '            .pwd_change, .program_status => |req| req.deinit(),\n'),
)
patch('src/apprt/action.zig', 'program_status: ProgramStatus',
    ('    resize_window: ResizeWindow,\n', '''    resize_window: ResizeWindow,

    /// A program reported its status (OSC 7501).
    program_status: ProgramStatus,
'''),
    ('        resize_window,\n', '        resize_window,\n        program_status,\n'),
    ('pub const Pwd = struct {\n', '''pub const ProgramStatus = struct {
    body: [:0]const u8,

    // Sync with: ghostty_action_program_status_s
    pub const C = extern struct {
        body: [*:0]const u8,
    };

    pub fn cval(self: ProgramStatus) C {
        return .{ .body = self.body.ptr };
    }
};

pub const Pwd = struct {
'''),
)
patch('include/ghostty.h', 'ghostty_action_program_status_s',
    ('} ghostty_action_pwd_s;\n', '''} ghostty_action_pwd_s;

// apprt.action.ProgramStatus.C
typedef struct {
  const char* body;
} ghostty_action_program_status_s;
'''),
    ('  GHOSTTY_ACTION_RESIZE_WINDOW,\n', '  GHOSTTY_ACTION_RESIZE_WINDOW,\n  GHOSTTY_ACTION_PROGRAM_STATUS,\n'),
    ('  ghostty_action_open_config_e open_config;\n} ghostty_action_u;', '  ghostty_action_open_config_e open_config;\n  ghostty_action_program_status_s program_status;\n} ghostty_action_u;'),
)
patch('src/Surface.zig', '.program_status',
    ('        .close => self.close(),\n', '''        .program_status => |w| {
            defer w.deinit();

            const str = try self.alloc.dupeSentinel(u8, w.slice(), 0);
            defer self.alloc.free(str);

            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .program_status,
                .{ .body = str },
            );
        },

        .close => self.close(),
'''),
    # The reset key binding resets the terminal without going through StreamHandler.
    ('''        .reset => {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());
            self.renderer_state.terminal.fullReset();
        },
''', '''        .reset => {
            {
                self.renderer_state.mutex.lockUncancelable(global.io());
                defer self.renderer_state.mutex.unlock(global.io());
                self.renderer_state.terminal.fullReset();
            }
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .program_status,
                .{ .body = "state=clear" },
            );
        },
'''),
)
patch('src/termio/stream_handler.zig', 'highostty_program_status',
    ('    seen_title: bool = false,\n', '''    seen_title: bool = false,

    /// True if an OSC 7501 report arrived since the last shell prompt.
    highostty_program_status: bool = false,
'''),
    ('''            .osc_unknown,
            .program_status,
            => {},
''', '''            .osc_unknown,
            => {},
'''),
    ('            .progress_report => self.progressReport(value),\n', '''            .progress_report => self.progressReport(value),
            .program_status => self.programStatus(value),
'''),
    ('        self.progressReport(.{ .state = .remove });\n', '''        self.progressReport(.{ .state = .remove });

        self.highostty_program_status = false;
        self.surfaceMessageWriter(.{ .program_status = .{ .stable = "state=clear" } });
'''),
    ('''            .fresh_line,
            .fresh_line_new_prompt,
            .new_command,
''', '''            .fresh_line,
            .new_command,
'''),
    ('            // Handled by Terminal, no special handling by us\n', '''            .fresh_line_new_prompt => if (self.highostty_program_status) {
                self.highostty_program_status = false;
                self.surfaceMessageWriter(.{ .program_status = .{ .stable = "prompt" } });
            },

            // Handled by Terminal, no special handling by us
'''),
    ('    /// Display a GUI progress report.\n', '''    /// Answer an OSC 7501 support query, or pass a report on to the surface.
    fn programStatus(self: *StreamHandler, cmd: terminal.osc.Command.ProgramStatus) void {
        switch (cmd) {
            .query => |terminator| switch (terminator) {
                inline else => |t| self.messageWriter(.{
                    .write_stable = "\\x1b]7501;" ++
                        terminal.osc.program_status.query_reply ++
                        comptime t.string(),
                }),
            },
            .report => |report| {
                const req = apprt.surface.Message.WriteReq.init(self.alloc, report.data) catch |err| {
                    log.warn("error notifying surface of program status err={}", .{err});
                    return;
                };
                self.highostty_program_status = true;
                self.surfaceMessageWriter(.{ .program_status = req });
            },
        }
    }

    /// Display a GUI progress report.
'''),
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
