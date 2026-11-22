//! What a host builds the launch picker from (`Alt+K d s`): the configurations of `.fugon/launch.zon`, which one `F5` would start, and what can be made when there is no file. Data only; the
//! core knows no list. `Runtime.launchList` and `Runtime.launchPlan` fill them (`runtime_dap.zig`).
const std = @import("std");
const settings = @import("settings.zig");

/// One configuration of the file, as the picker shows it (strings owned by the `LaunchList`).
pub const LaunchEntry = struct {
    /// Its index in the file: what `Command.debug_start_with` takes.
    index: usize,
    /// The name, or `launch` when the file gives none.
    name: []const u8,
    /// The language tag the configuration is for (`zig`), empty for any.
    language: []const u8,
    /// The program as written (`${...}` not filled in).
    program: []const u8,
};

/// What F5 would do.
pub const LaunchPlan = enum {
    /// Start the configuration used last in this session.
    start_last,
    /// Start the file's `.default`, or its only configuration.
    start_default,
    /// Nothing to start without asking: a host opens the picker (no file, a bad file, no default and nothing run yet).
    pick,
};

pub const LaunchList = struct {
    /// `.fugon/launch.zon` is there.
    present: bool = false,
    /// One line when the file is there and bad (`launch.zon:3:5: ...`); empty otherwise.
    problem: []u8 = &.{},
    /// The configurations: those for the current buffer's language first, the others after, each group in the file's order. Empty when the file is not there or bad.
    entries: []LaunchEntry = &.{},
    /// Index into `entries` of the file's `.default`, and of the one run last in this session; null for none.
    default_entry: ?usize = null,
    last_entry: ?usize = null,
    /// The current buffer's language tag (`zig`; empty when it has no language or no file).
    language: []u8 = &.{},
    /// The language's name to show (`Zig`, `Rust`; empty with no language). TODO: filled by `Runtime.launchList` (from the language table's `title`).
    language_title: []u8 = &.{},
    /// What `Settings.launch_default` says to do when there is no launch file (`ask`: a host opens the picker). TODO: filled by `Runtime.launchList`.
    no_file: settings.LaunchDefault = .ask,
    /// The built-in default configuration for that language exists (`debug_start_builtin` and `debug_create_launch` can do something).
    can_default: bool = false,

    pub fn deinit(self: *LaunchList, gpa: std.mem.Allocator) void {
        gpa.free(self.problem);
        for (self.entries) |e| {
            gpa.free(e.name);
            gpa.free(e.language);
            gpa.free(e.program);
        }
        gpa.free(self.entries);
        gpa.free(self.language);
        gpa.free(self.language_title);
        self.* = .{};
    }
};
