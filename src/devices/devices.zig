const std = @import("std");
const root = @import("root");
const system = root.system;
const debug = root.debug;
const interop = root.interop;
const utils = root.utils;
const capabilities = root.capabilities;

const log = std.log.scoped(.devices);

const Device = root.lib.common.devices.Device;
const DeviceStatus = root.lib.common.devices.Status;
const RegisterDeviceInfo = root.lib.common.devices.RegisterInfo;
const Result = interop.Result;
const Guid = utils.Guid;

var arena: std.heap.ArenaAllocator = undefined;
var allocator: std.mem.Allocator = undefined;

var head: ?*Device = null;
var devices_map: std.AutoHashMapUnmanaged(usize, *Device) = .empty;
var devices_count: usize = 0;
var last_assigned_id: usize = 0;

const OnDeviceRegisterEntryCtx = extern struct {
    guid: Guid,
    subclass: usize,

    pub fn isNull(self: *@This()) bool {
        return self.guid.isZero();
    }
};
const OnDeviceRegisterEntry = struct {
    context: []const OnDeviceRegisterEntryCtx,
    callback: root.lib.callables.device.on_registered_callback,
};
var device_register_callbacks: std.ArrayListUnmanaged(OnDeviceRegisterEntry) = .empty;

pub fn init() void {
    log.debug(" ## Setting up devices service...", .{});

    arena = .init(root.mem.heap.kernel_buddy_allocator);
    allocator = arena.allocator();

    capabilities.comptime_register_callable(Guid.zero(), "Devices", "list", @ptrCast(&lsdev)) catch unreachable;
    capabilities.comptime_register_callable(Guid.zero(), "Devices", "register", @ptrCast(&c__register_devices)) catch unreachable;
    capabilities.comptime_register_callable(Guid.zero(), "Devices", "remove", @ptrCast(&c__remove_device)) catch unreachable;
    capabilities.comptime_register_callable(Guid.zero(), "Devices", "set_status", @ptrCast(&c__set_status)) catch unreachable;
    capabilities.comptime_register_callable(Guid.zero(), "Devices", "control", @ptrCast(&c__control)) catch unreachable;
    capabilities.comptime_register_callable(Guid.zero(), "Devices", "foreach_devices", @ptrCast(&foreach_devices)) catch unreachable;
}

fn register_device(
    devname: []const u8,
    identifier: Guid,
    specifier: usize,
    interface: Guid,
    canSee: root.lib.Privilege,
    canRead: root.lib.Privilege,
    canControl: root.lib.Privilege,
    status: DeviceStatus,
    implPointer: *anyopaque,
    implVtable: *const root.lib.common.devices.VTable,
) !struct { id: usize, status: DeviceStatus } {
    const nameclone = allocator.dupeSentinel(u8, devname, 0) catch root.oom_panic();
    errdefer allocator.free(nameclone);

    const dev = allocator.create(Device) catch root.oom_panic();
    errdefer allocator.free(dev);

    const index = brk: {
        var idx: usize = last_assigned_id +% 1;
        while (devices_map.contains(idx) or idx == 0) idx = idx +% 1;
        break :brk idx;
    };

    dev.* = .{
        .id = index,
        .name = nameclone,
        .identifier = identifier,
        .specifier = specifier,
        .interface = interface,
        .status = if (status == .unset) .unbinded else status,
        .canSee = canSee,
        .canRead = canRead,
        .canControl = canControl,
        .implPointer = implPointer,
        .implVtable = implVtable,
    };

    devices_map.put(allocator, index, dev) catch root.oom_panic();
    devices_count += 1;
    run_device_registered_all_callbacks(index, dev);

    if (head == null) {
        head = dev;
        dev.previousDevice = dev;
        dev.nextDevice = dev;
    } else {
        dev.nextDevice = head.?;
        dev.previousDevice = head.?.previousDevice;
        head.?.previousDevice.nextDevice = dev;
        head.?.previousDevice = dev;
    }

    log.debug("Registered device {s} in slot {}", .{ dev.name, index });

    return .{
        .id = index,
        .status = dev.status,
    };
}
fn remove_device(dev: usize) !void {
    if (dev == 0) return error.DoesNotExist;
    const d = devices_map.get(dev);
    if (d == null) return error.DoesNotExist;

    allocator.destroy(d.?);
    _ = devices_map.remove(dev);
    devices_count -= 1;
}
fn set_status(dev: usize, status: DeviceStatus) !void {
    if (dev == 0) return error.DoesNotExist;
    const d = devices_map.get(dev);
    if (d == null) return error.DoesNotExist;

    d.?.status = status;
}

fn c__register_devices(devInfoPtr: [*]RegisterDeviceInfo, devInfoCount: usize) callconv(.c) Result(void) {
    const devInfo = devInfoPtr[0..devInfoCount];

    var i: usize = 0;
    var lastError: ?anyerror = null;

    while (lastError == null and i < devInfoCount) {
        var dev = &devInfo[i];
        const result = register_device(
            std.mem.sliceTo(dev.name, 0),
            dev.identifier,
            dev.specifier,
            dev.interface,
            dev.flags.canSee,
            dev.flags.canReed,
            dev.flags.canWrite,
            dev.status,
            dev.implPointer,
            dev.implVtable,
        ) catch |err| {
            lastError = err;
            break;
        };

        dev.id = result.id;
        dev.status = result.status;

        i += 1;
    }

    if (lastError) |lerr| {
        for (0..i) |j| {
            var dev: *RegisterDeviceInfo = &devInfo[j];
            remove_device(dev.id) catch unreachable;
            dev.id = 0;
            dev.status = .failed;
        }
        return .frombuiltin(lerr);
    }

    return .retvoid();
}
fn c__remove_device(dev: usize) callconv(.c) Result(void) {
    return .frombuiltin(remove_device(dev));
}
fn c__set_status(dev: usize, status: DeviceStatus) callconv(.c) Result(void) {
    return .frombuiltin(set_status(dev, status));
}
fn c__control(dev: usize, ctlValue: [*]usize, ctlLen: usize) callconv(.c) Result(usize) {
    if (dev == 0) return .err(.notFound);
    const d = devices_map.get(dev);
    if (d) |device| {
        const res = device.implVtable.control(
            device.implPointer,
            ctlValue,
            ctlLen,
        );
        if (!res.isok()) return res;
    } else return .err(.notFound);

    return .val(0);
}

fn on_device_registered_bind(callback: *const anyopaque, ctx: ?*anyopaque) callconv(.c) bool {
    const devidlist = brk: {
        if (ctx == null) return false;
        const devlist: [*]OnDeviceRegisterEntryCtx = @ptrCast(@alignCast(ctx.?));
        var i: usize = 0;
        while (!devlist[i].isNull()) i += 1;
        break :brk devlist[0..i];
    };

    const entry = OnDeviceRegisterEntry{
        .callback = @ptrCast(@alignCast(callback)),
        .context = devidlist,
    };
    device_register_callbacks.append(allocator, entry) catch root.oom_panic();

    run_all_devices_registered_callback(entry);
    return true;
}
fn on_pci_device_probe_unbind(callback: *const anyopaque) callconv(.c) void {
    for (device_register_callbacks.items, 0..) |i, idx| {
        if (@intFromPtr(i.callback) == @intFromPtr(callback)) {
            _ = device_register_callbacks.swapRemove(idx);
            break;
        }
    }
}

fn run_device_registered_all_callbacks(i: usize, dev: *Device) void {
    for (device_register_callbacks.items) |e| {
        const ctx = e.context;
        _ = ctx;
        _ = i;
        _ = dev;

        //for (ctx) |ii| {
        //    if (ii.guid != dev.identifier) continue;
        //    if (ii.subclass != 0 and dev.subclass != ii.subclass) continue;

        //    e.callback(i);
        //    break;
        //}
    }
}
fn run_all_devices_registered_callback(entry: OnDeviceRegisterEntry) void {
    var iterator = devices_map.iterator();

    while (iterator.next()) |dev| {
        for (entry.context) |contexts| {
            if (contexts.guid != dev.?.identifier) continue;
            if (contexts.subclass != 0 and dev.?.subclass != contexts.subclass) continue;

            entry.callback(dev.key_ptr.*);
        }
    }
}

pub fn foreach_devices(devInfo: *?*const Device, identifier: Guid, specifier: usize, interface: Guid) callconv(.c) Result(bool) {
    if (head == null) return .val(false);

    if (devInfo.* != null and devInfo.*.?.nextDevice == head) {
        devInfo.* = null;
        return .val(false);
    }
    var d = if (devInfo.*) |a| a.nextDevice else head.?;

    while (!match(d, identifier, specifier, interface)) {
        if (d.nextDevice == head) {
            devInfo.* = null;
            return .val(false);
        }
        d = d.nextDevice;
    }

    devInfo.* = d;
    return .val(true);
}
fn match(d: *const Device, identifier: Guid, specifier: usize, interface: Guid) bool {
    return (identifier.isZero() or d.identifier == identifier) and
        (specifier == 0 or d.specifier == specifier) and
        (interface.isZero() or d.interface == interface);
}

pub fn lsdev() callconv(.c) void {
    log.warn("lsdev", .{});
    log.info("Listing registered devices ({}):", .{devices_count});

    var dev: ?*const Device = null;
    while (foreach_devices(&dev, .zero(), 0, .zero()).asbuiltin() catch false) {
        log.info("{f}", .{dev.?});
    }
}
