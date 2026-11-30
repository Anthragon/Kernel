const std = @import("std");
const sys = @import("system");
const root = @import("root");

const debug = root.debug;
const serial = debug.serial;

pub const options: std.Options = .{
    .page_size_min = sys.std_options.page_size_min,
    .page_size_max = sys.std_options.page_size_max,

    .enable_segfault_handler = false,

    .logFn = logFn,
};

pub fn logFn(
    comptime message_level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    debug.print(
        message_level,
        scope,
        format,
        false,
        true,
        args,
    );
}
