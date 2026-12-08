//! Minimal C bindings for the grabber binary.
//!
//! We hand-declare the IOKit / CoreFoundation symbols we need
//! instead of using `@cImport`. Zig 0.14's C translator chokes on
//! `iokit_common_err(return)` (a macro that uses `return` as a
//! parameter name) deep in `IOReturn.h`, and the resulting
//! `@compileError` sentinel is reachable through the module's
//! semantic analysis even when we don't name the macro ourselves.
//!
//! The ABI of these symbols is stable across macOS versions, so
//! mirroring the signatures here is straightforward and keeps the
//! grabber's surface narrow (no Cocoa, no Carbon, no ObjC runtime).

const std = @import("std");

// CoreFoundation opaque types — pointers to "Ref" types are how
// Apple frameworks model handles. We use anyopaque so we don't have
// to mirror the underlying structs.
pub const CFTypeRef = ?*anyopaque;
pub const CFAllocatorRef = ?*anyopaque;
pub const CFArrayRef = ?*anyopaque;
pub const CFArrayCallBacks = anyopaque;
pub const CFMutableArrayRef = ?*anyopaque;
pub const CFDictionaryRef = ?*anyopaque;
pub const CFDictionaryKeyCallBacks = anyopaque;
pub const CFDictionaryValueCallBacks = anyopaque;
pub const CFMutableDictionaryRef = ?*anyopaque;
pub const CFNumberRef = ?*anyopaque;
pub const CFStringRef = ?*anyopaque;
pub const CFRunLoopRef = ?*anyopaque;
pub const CFRunLoopTimerRef = ?*anyopaque;
pub const CFRunLoopSourceRef = ?*anyopaque;
pub const CFFileDescriptorRef = ?*anyopaque;
pub const CFFileDescriptorNativeDescriptor = c_int;
pub const CFOptionFlags = u64;

pub const CFIndex = isize;
pub const CFTimeInterval = f64;
pub const CFAbsoluteTime = f64;
pub const Boolean = u8;

pub const CFNumberType = c_int;
pub const kCFNumberSInt32Type: CFNumberType = 3;

pub const CFStringEncoding = u32;
pub const kCFStringEncodingUTF8: CFStringEncoding = 0x08000100;

pub const CFRunLoopRunResult = c_int;
pub const kCFRunLoopRunFinished: CFRunLoopRunResult = 1;
pub const kCFRunLoopRunStopped: CFRunLoopRunResult = 2;
pub const kCFRunLoopRunTimedOut: CFRunLoopRunResult = 3;
pub const kCFRunLoopRunHandledSource: CFRunLoopRunResult = 4;

pub const CFRunLoopTimerCallBack = ?*const fn (CFRunLoopTimerRef, ?*anyopaque) callconv(.c) void;

pub const CFRunLoopTimerContext = extern struct {
    version: CFIndex = 0,
    info: ?*anyopaque = null,
    retain: ?*const fn (?*const anyopaque) callconv(.c) ?*const anyopaque = null,
    release: ?*const fn (?*const anyopaque) callconv(.c) void = null,
    copyDescription: ?*const fn (?*const anyopaque) callconv(.c) CFStringRef = null,
};

pub extern const kCFAllocatorDefault: CFAllocatorRef;
pub extern const kCFTypeArrayCallBacks: CFArrayCallBacks;
pub extern const kCFTypeDictionaryKeyCallBacks: CFDictionaryKeyCallBacks;
pub extern const kCFTypeDictionaryValueCallBacks: CFDictionaryValueCallBacks;
pub extern const kCFRunLoopDefaultMode: CFStringRef;

pub extern fn CFRelease(cf: CFTypeRef) void;
pub extern fn CFArrayCreateMutable(allocator: CFAllocatorRef, capacity: CFIndex, callbacks: *const CFArrayCallBacks) CFMutableArrayRef;
pub extern fn CFArrayAppendValue(array: CFMutableArrayRef, value: ?*const anyopaque) void;
pub extern fn CFDictionaryCreateMutable(
    allocator: CFAllocatorRef,
    capacity: CFIndex,
    keyCallBacks: *const CFDictionaryKeyCallBacks,
    valueCallBacks: *const CFDictionaryValueCallBacks,
) CFMutableDictionaryRef;
pub extern fn CFDictionarySetValue(dict: CFMutableDictionaryRef, key: ?*const anyopaque, value: ?*const anyopaque) void;
pub extern fn CFRetain(cf: ?*const anyopaque) ?*const anyopaque;
pub extern fn CFNumberCreate(allocator: CFAllocatorRef, type_: CFNumberType, valuePtr: *const anyopaque) CFNumberRef;
pub extern fn CFStringCreateWithCString(allocator: CFAllocatorRef, cstr: [*:0]const u8, encoding: CFStringEncoding) CFStringRef;
pub extern fn CFAbsoluteTimeGetCurrent() CFAbsoluteTime;

pub extern fn CFRunLoopGetCurrent() CFRunLoopRef;
pub extern fn CFRunLoopRunInMode(mode: CFStringRef, seconds: CFTimeInterval, returnAfterSourceHandled: Boolean) CFRunLoopRunResult;
pub extern fn CFRunLoopStop(rl: CFRunLoopRef) void;
pub extern fn CFRunLoopAddTimer(rl: CFRunLoopRef, timer: CFRunLoopTimerRef, mode: CFStringRef) void;
pub extern fn CFRunLoopTimerInvalidate(timer: CFRunLoopTimerRef) void;
pub extern fn CFRunLoopAddSource(rl: CFRunLoopRef, source: CFRunLoopSourceRef, mode: CFStringRef) void;
pub extern fn CFRunLoopRemoveSource(rl: CFRunLoopRef, source: CFRunLoopSourceRef, mode: CFStringRef) void;

pub const CFFileDescriptorCallBack = ?*const fn (CFFileDescriptorRef, CFOptionFlags, ?*anyopaque) callconv(.c) void;

pub const CFFileDescriptorContext = extern struct {
    version: CFIndex = 0,
    info: ?*anyopaque = null,
    retain: ?*const fn (?*const anyopaque) callconv(.c) ?*const anyopaque = null,
    release: ?*const fn (?*const anyopaque) callconv(.c) void = null,
    copyDescription: ?*const fn (?*const anyopaque) callconv(.c) CFStringRef = null,
};

pub const kCFFileDescriptorReadCallBack: CFOptionFlags = 1 << 0;
pub const kCFFileDescriptorWriteCallBack: CFOptionFlags = 1 << 1;

pub extern fn CFFileDescriptorCreate(
    allocator: CFAllocatorRef,
    fd: CFFileDescriptorNativeDescriptor,
    closeOnInvalidate: Boolean,
    callout: CFFileDescriptorCallBack,
    context: *CFFileDescriptorContext,
) CFFileDescriptorRef;
pub extern fn CFFileDescriptorEnableCallBacks(f: CFFileDescriptorRef, callBackTypes: CFOptionFlags) void;
pub extern fn CFFileDescriptorCreateRunLoopSource(allocator: CFAllocatorRef, f: CFFileDescriptorRef, order: CFIndex) CFRunLoopSourceRef;
pub extern fn CFFileDescriptorInvalidate(f: CFFileDescriptorRef) void;
pub extern fn CFRunLoopTimerCreate(
    allocator: CFAllocatorRef,
    fireDate: CFAbsoluteTime,
    interval: CFTimeInterval,
    flags: u32,
    order: CFIndex,
    callout: CFRunLoopTimerCallBack,
    context: *CFRunLoopTimerContext,
) CFRunLoopTimerRef;
/// Re-arm an existing (repeating) timer in place — the steady-state
/// path of the vhidd heartbeat watchdog, avoiding a create/destroy
/// cycle per heartbeat.
pub extern fn CFRunLoopTimerSetNextFireDate(timer: CFRunLoopTimerRef, fireDate: CFAbsoluteTime) void;

// IOKit / HID. IOHID*Ref are also opaque.
pub const IOReturn = c_int;
pub const kIOReturnSuccess: IOReturn = 0;
// Constants follow IOReturn.h: sys_iokit | sub_iokit_common (0xE0000000)
// + per-error sub-code. iokit_common_err(0x2c1), etc.
pub const kIOReturnNotPrivileged: IOReturn = @bitCast(@as(u32, 0xE00002C1));
pub const kIOReturnNotPermitted: IOReturn = @bitCast(@as(u32, 0xE00002E2));
pub const kIOReturnExclusiveAccess: IOReturn = @bitCast(@as(u32, 0xE00002C5));

pub const IOOptionBits = u32;
pub const kIOHIDOptionsTypeNone: IOOptionBits = 0x0;
pub const kIOHIDOptionsTypeSeizeDevice: IOOptionBits = 0x1;

pub const IOHIDManagerRef = ?*anyopaque;
pub const IOHIDDeviceRef = ?*anyopaque;
pub const IOHIDElementRef = ?*anyopaque;
pub const IOHIDValueRef = ?*anyopaque;

pub const IOHIDValueCallback = ?*const fn (
    context: ?*anyopaque,
    result: IOReturn,
    sender: ?*anyopaque,
    value: IOHIDValueRef,
) callconv(.c) void;

// Matching dictionary keys (string constants in IOHIDKeys.h).
pub const kIOHIDVendorIDKey: [*:0]const u8 = "VendorID";
pub const kIOHIDProductIDKey: [*:0]const u8 = "ProductID";
pub const kIOHIDPrimaryUsagePageKey: [*:0]const u8 = "PrimaryUsagePage";
pub const kIOHIDPrimaryUsageKey: [*:0]const u8 = "PrimaryUsage";
/// Matching key for the device's bus transport ("USB", "Bluetooth",
/// "FIFO", "SPI", ...). Unlike "Built-In" (which IOHIDManager matching
/// silently ignores), Transport *is* honored by device-matching, so we
/// use it to scope the VID/PID-less FIFO built-in to internal-bus
/// keyboards and keep external USB/Bluetooth keyboards out of the match.
pub const kIOHIDTransportKey: [*:0]const u8 = "Transport";
/// Per-device property: how long (in ms) Apple's keyboard firmware
/// waits before treating a caps_lock press as a toggle. Default ~150.
/// Setting it to 0 disables the firmware-level toggle entirely so
/// caps_lock acts like any other key under our seize. Same trick
/// Karabiner-Elements uses to suppress caps_lock-on-hold on built-in
/// MacBook keyboards.
pub const kIOHIDKeyboardCapsLockDelayOverrideKey: [*:0]const u8 = "HIDKeyboardCapsLockDelayOverride";

// HID usage pages / usages relevant to seize matching.
pub const kHIDPage_GenericDesktop: i32 = 0x01;
pub const kHIDUsage_GD_Keyboard: i32 = 0x06;

pub extern fn IOHIDManagerCreate(allocator: CFAllocatorRef, options: IOOptionBits) IOHIDManagerRef;
pub extern fn IOHIDManagerOpen(manager: IOHIDManagerRef, options: IOOptionBits) IOReturn;
pub extern fn IOHIDManagerClose(manager: IOHIDManagerRef, options: IOOptionBits) IOReturn;
pub extern fn IOHIDManagerSetDeviceMatchingMultiple(manager: IOHIDManagerRef, multiple: CFArrayRef) void;
pub extern fn IOHIDManagerRegisterInputValueCallback(manager: IOHIDManagerRef, callback: IOHIDValueCallback, context: ?*anyopaque) void;
pub extern fn IOHIDManagerScheduleWithRunLoop(manager: IOHIDManagerRef, runLoop: CFRunLoopRef, mode: CFStringRef) void;
pub extern fn IOHIDManagerUnscheduleFromRunLoop(manager: IOHIDManagerRef, runLoop: CFRunLoopRef, mode: CFStringRef) void;
pub extern fn IOHIDManagerCopyDevices(manager: IOHIDManagerRef) ?*anyopaque; // CFSetRef
pub extern fn CFSetGetCount(theSet: ?*anyopaque) CFIndex;
pub extern fn CFSetGetValues(theSet: ?*anyopaque, values: [*]?*const anyopaque) void;
pub extern fn IOHIDDeviceSetProperty(device: IOHIDDeviceRef, key: CFStringRef, property: CFTypeRef) Boolean;

// Private IOHIDEventSystemClient API. These symbols are in
// IOKit.framework but live in the private header
// <IOKit/hidsystem/IOHIDEventSystemClient.h>. Karabiner-Elements uses
// them — without this path the standard `IOHIDDeviceSetProperty(...,
// HIDKeyboardCapsLockDelayOverride, 0)` returns success but the
// property doesn't persist (firmware caps_lock toggle keeps firing).
pub const IOHIDEventSystemClientRef = ?*anyopaque;
pub const IOHIDServiceClientRef = ?*anyopaque;

pub extern fn IOHIDEventSystemClientCreateSimpleClient(allocator: CFAllocatorRef) IOHIDEventSystemClientRef;
pub extern fn IOHIDEventSystemClientCopyServices(client: IOHIDEventSystemClientRef) CFArrayRef;
pub extern fn IOHIDServiceClientGetRegistryID(service: IOHIDServiceClientRef) u64;
pub extern fn IOHIDServiceClientSetProperty(service: IOHIDServiceClientRef, key: CFStringRef, property: CFTypeRef) Boolean;
pub extern fn IOHIDServiceClientCopyProperty(service: IOHIDServiceClientRef, key: CFStringRef) CFTypeRef;
pub extern fn CFArrayGetCount(theArray: CFArrayRef) CFIndex;
pub extern fn CFArrayGetValueAtIndex(theArray: CFArrayRef, idx: CFIndex) ?*const anyopaque;
pub extern fn CFNumberGetValue(number: CFNumberRef, type_: CFNumberType, valuePtr: *anyopaque) Boolean;

pub extern fn IOHIDValueGetElement(value: IOHIDValueRef) IOHIDElementRef;
pub extern fn IOHIDValueGetIntegerValue(value: IOHIDValueRef) CFIndex;
pub extern fn IOHIDElementGetUsagePage(element: IOHIDElementRef) u32;
pub extern fn IOHIDElementGetUsage(element: IOHIDElementRef) u32;

// Per-device add/remove notifications. IOHIDManagerOpen by itself
// matches the devices present at open time; without these callbacks
// devices that re-enumerate after sleep/wake (or unplug/replug) are
// invisible to us — the manager keeps holding stale IOHIDDeviceRefs
// and we never get input from the new instance.
pub const IOHIDDeviceCallback = ?*const fn (
    context: ?*anyopaque,
    result: IOReturn,
    sender: ?*anyopaque,
    device: IOHIDDeviceRef,
) callconv(.c) void;

pub extern fn IOHIDManagerRegisterDeviceMatchingCallback(
    manager: IOHIDManagerRef,
    callback: IOHIDDeviceCallback,
    context: ?*anyopaque,
) void;
pub extern fn IOHIDManagerRegisterDeviceRemovalCallback(
    manager: IOHIDManagerRef,
    callback: IOHIDDeviceCallback,
    context: ?*anyopaque,
) void;
pub extern fn IOHIDDeviceGetProperty(device: IOHIDDeviceRef, key: CFStringRef) CFTypeRef;
// Read a registry node's 64-bit entry ID. DeviceNotify logs it so a
// re-enumeration is visible in the forensic log (old id terminates, new
// id matches).
pub extern fn IORegistryEntryGetRegistryEntryID(entry: io_service_t, entryID: *u64) IOReturn;
// Read one property off a registry node (DeviceNotify: VendorID /
// ProductID / Built-In of a keyboard that just enumerated). Caller releases.
pub extern fn IORegistryEntryCreateCFProperty(entry: io_service_t, key: CFStringRef, allocator: CFAllocatorRef, options: IOOptionBits) CFTypeRef;
pub const CFTypeID = c_ulong;
pub extern fn CFGetTypeID(cf: ?*const anyopaque) CFTypeID;
pub extern fn CFNumberGetTypeID() CFTypeID;
pub extern fn CFBooleanGetTypeID() CFTypeID;

// IOService / IOHIDSystem client. Used by HidSystem.zig to force
// caps_lock state off after Apple's MacBook keyboard firmware toggles
// it through a side channel that IOHIDManager seize doesn't capture.
pub const mach_port_t = u32;
pub const task_port_t = mach_port_t;
pub const io_object_t = mach_port_t;
pub const io_service_t = io_object_t;
pub const io_connect_t = io_object_t;

pub const kIOMainPortDefault: mach_port_t = 0;
// IOHIDSystem's user-client connect type for parameter access (the
// type used to call IOHIDSet/GetModifierLockState). Defined in
// <IOKit/hidsystem/IOHIDShared.h>.
pub const kIOHIDParamConnectType: u32 = 1;
// Selector for IOHIDSet/GetModifierLockState. From <IOKit/hidsystem/IOLLEvent.h>.
pub const NX_MODIFIERKEY_ALPHALOCK: c_int = 0;

// `mach_task_self()` is a macro expanding to this global; export it
// directly so we don't need a C wrapper.
pub extern var mach_task_self_: mach_port_t;

pub extern fn IOServiceMatching(name: [*:0]const u8) CFMutableDictionaryRef;
pub extern fn IOServiceGetMatchingService(masterPort: mach_port_t, matching: CFDictionaryRef) io_service_t;

// IOService matched/terminated notifications — the event-driven trigger
// for re-seizing when a keyboard (re-)enumerates. DeviceNotify.zig
// registers a kIOFirstMatchNotification + kIOTerminatedNotification on a
// keyboard matching dict; the kernel fires the callback with an iterator
// the callback must drain (IOIteratorNext to exhaustion) both to read
// the changed services AND to re-arm the notification.
pub const io_iterator_t = io_object_t;
pub const IO_OBJECT_NULL: io_object_t = 0;
// io_name_t notification-type strings (IOKitKeys.h).
pub const kIOFirstMatchNotification: [*:0]const u8 = "IOServiceFirstMatch";
pub const kIOTerminatedNotification: [*:0]const u8 = "IOServiceTerminate";
// Matching-dict provider class + keyboard usage keys (present on the
// built-in keyboard's IOHIDDevice node; verified via ioreg).
pub const kIOHIDDeviceKey: [*:0]const u8 = "IOHIDDevice";
// kIOHIDPrimaryUsagePageKey / kIOHIDPrimaryUsageKey and the
// kHIDPage_GenericDesktop / kHIDUsage_GD_Keyboard values are already
// defined above (shared with HidSeize's matching dicts).

pub const IOServiceMatchingCallback = ?*const fn (refcon: ?*anyopaque, iterator: io_iterator_t) callconv(.c) void;
pub extern fn IONotificationPortCreate(mainPort: mach_port_t) IONotificationPortRef;
pub extern fn IOServiceAddMatchingNotification(
    notifyPort: IONotificationPortRef,
    notificationType: [*:0]const u8,
    matching: CFDictionaryRef,
    callback: IOServiceMatchingCallback,
    refCon: ?*anyopaque,
    notification: *io_iterator_t,
) IOReturn;
pub extern fn IOIteratorNext(iterator: io_iterator_t) io_object_t;
pub extern fn IOServiceGetMatchingServices(mainPort: mach_port_t, matching: CFDictionaryRef, existing: *io_iterator_t) IOReturn;
pub extern fn IOServiceOpen(service: io_service_t, owningTask: task_port_t, type_: u32, connect: *io_connect_t) IOReturn;
pub extern fn IOServiceClose(connect: io_connect_t) IOReturn;
pub extern fn IOObjectRelease(object: io_object_t) IOReturn;
pub extern fn IOHIDSetModifierLockState(handle: io_connect_t, selector: c_int, state: u8) IOReturn;
pub extern fn IOHIDGetModifierLockState(handle: io_connect_t, selector: c_int, state: *u8) IOReturn;

// IONotificationPort — run-loop-integrated delivery port for IOKit
// notifications. DeviceNotify creates one (IONotificationPortCreate,
// declared with the IOService notification bindings above) and adds its
// keyboard match/terminate run-loop source to the current run loop.
pub const IONotificationPortRef = ?*anyopaque;
pub extern fn IONotificationPortGetRunLoopSource(notify: IONotificationPortRef) CFRunLoopSourceRef;
pub extern fn IONotificationPortDestroy(notify: IONotificationPortRef) void;

// System sleep/wake notifications via the root power-management domain.
// PowerNotify uses these to RELEASE the seize on will-sleep and
// re-acquire it on power-on, so the seize never spans the sleep power
// transition (a seize held across sleep goes stale: same device id,
// matched_count=1, but the event pipe is dead). Can/WillSleep must be
// acked with IOAllowPowerChange or sleep is blocked. messageArgument is
// a void* on the API but used as a `long` notification id for the ack.
// IOMessage.h: iokit_common_msg(x) = 0xE0000000 | x.
pub const kIOMessageCanSystemSleep: u32 = 0xE0000270;
pub const kIOMessageSystemWillSleep: u32 = 0xE0000280;
pub const kIOMessageSystemWillPowerOn: u32 = 0xE0000320;
pub const kIOMessageSystemHasPoweredOn: u32 = 0xE0000300;

pub const IOServiceInterestCallback = ?*const fn (
    refcon: ?*anyopaque,
    service: io_service_t,
    messageType: u32,
    messageArgument: ?*anyopaque,
) callconv(.c) void;

pub extern fn IORegisterForSystemPower(
    refcon: ?*anyopaque,
    thePortRef: *IONotificationPortRef,
    callback: IOServiceInterestCallback,
    notifier: *io_object_t,
) io_connect_t;
pub extern fn IODeregisterForSystemPower(notifier: *io_object_t) IOReturn;
pub extern fn IOAllowPowerChange(kernelPort: io_connect_t, notificationID: isize) IOReturn;

// IOPowerSources (IOKit/ps/IOPowerSources.h) — battery / power-source
// state. PowerSourceNotify (Debug/ReleaseSafe diagnostics only) logs a
// line on every power-source change so low-battery transitions — a
// suspected trigger of the mid-session dead-keyboard mode — become
// visible in the log. Event-driven, no polling.

pub const IOPowerSourceCallbackType = *const fn (context: ?*anyopaque) callconv(.c) void;

/// Returns a runloop source that fires the callback on any power-source
/// change (AC<->battery, capacity change, low-battery warning).
pub extern fn IOPSNotificationCreateRunLoopSource(
    callback: IOPowerSourceCallbackType,
    context: ?*anyopaque,
) CFRunLoopSourceRef;

pub extern fn IOPSCopyPowerSourcesInfo() CFTypeRef;
pub extern fn IOPSCopyPowerSourcesList(blob: CFTypeRef) CFArrayRef;
pub extern fn IOPSGetPowerSourceDescription(blob: CFTypeRef, ps: CFTypeRef) CFDictionaryRef;

/// System-wide kIOPSLowBatteryWarning* level.
pub extern fn IOPSGetBatteryWarningLevel() c_int;
pub const kIOPSLowBatteryWarningNone: c_int = 1;
pub const kIOPSLowBatteryWarningEarly: c_int = 2;
pub const kIOPSLowBatteryWarningFinal: c_int = 3;

// IOPSKeys.h string keys/values. These are C #define string literals,
// not exported symbols — create transient CFStrings from them at use
// sites (same pattern as the kIOHID*Key matching keys).
pub const kIOPSPowerSourceStateKey = "Power Source State";
pub const kIOPSACPowerValue = "AC Power";
pub const kIOPSCurrentCapacityKey = "Current Capacity";
pub const kIOPSMaxCapacityKey = "Max Capacity";
pub const kIOPSIsChargingKey = "Is Charging";

// CF read helpers for parsing the IOPS description dictionaries.
pub const CFBooleanRef = ?*const anyopaque;
pub extern fn CFDictionaryGetValue(theDict: CFDictionaryRef, key: ?*const anyopaque) ?*const anyopaque;
pub extern fn CFBooleanGetValue(boolean: CFBooleanRef) Boolean;
pub const CFComparisonResult = c_long;
pub const kCFCompareEqualTo: CFComparisonResult = 0;
pub extern fn CFStringCompare(s1: CFStringRef, s2: CFStringRef, flags: c_ulong) CFComparisonResult;

// Map a seized IOHIDDevice back to its IORegistry node so we can log the
// seized device's registry entry id (observability: which device the
// seize actually holds, vs the live keyboard).
pub extern fn IOHIDDeviceGetService(device: IOHIDDeviceRef) io_service_t;

// libc time — for local-time log timestamps so grabber events correlate
// with `pmset -g log` wake/sleep times. We only read the first three
// `struct tm` fields (sec/min/hour), so the rest of the layout being
// approximate is harmless.
pub const time_t = c_long;
pub const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};
pub extern fn time(t: ?*time_t) time_t;
pub extern fn localtime_r(timep: *const time_t, result: *Tm) ?*Tm;

// SystemConfiguration — read the active console user uid. D5 uses
// this to apply rules only from the foreground user's agent (so
// fast-user-switching doesn't get caps_lock-as-ctrl set up by a
// background user's stored rules).
//
// We poll on a CFRunLoopTimer rather than subscribing to change
// notifications — one syscall every few seconds is cheaper than the
// SC notification dance and the responsiveness is fine for
// user-switch (humans don't notice 3s).
pub const SCDynamicStoreRef = ?*anyopaque;
pub const uid_t = u32;
pub const gid_t = u32;

pub extern fn SCDynamicStoreCopyConsoleUser(
    store: SCDynamicStoreRef,
    uid_out: ?*uid_t,
    gid_out: ?*gid_t,
) CFStringRef;

// CoreGraphics — read-only access to the system's modifier state.
// Used to detect when Apple's firmware-level caps_lock toggle has
// fired against our intent (so we can flip it back via a vhidd-
// injected caps_lock toggle). Read-only call works for any process;
// the matching IOHIDSetModifierLockState write does not.
pub const CGEventFlags = u64;
pub const CGEventSourceStateID = c_int;
pub const kCGEventSourceStateHIDSystemState: CGEventSourceStateID = 1;
pub const kCGEventFlagMaskAlphaShift: CGEventFlags = 0x10000;
/// fn (the "function" / globe key on Apple keyboards). Set in
/// CGEventFlags when fn is held. We use this to bypass the F-row
/// media-key translation: `fn+F12` should produce F12 on the
/// keyboard like default Apple behavior, not volume_up.
pub const kCGEventFlagMaskSecondaryFn: CGEventFlags = 0x800000;
pub extern fn CGEventSourceFlagsState(stateID: CGEventSourceStateID) CGEventFlags;

// libc bits (geteuid for the seize permission check).
pub extern fn geteuid() c_uint;

// recv(2) for the subscription EOS check. CFFileDescriptor calls our
// callback when the fd becomes readable; we use MSG_PEEK | MSG_DONTWAIT
// to distinguish "peer closed" from "peer wrote unexpected data". Zig's
// std.Io doesn't expose MSG_PEEK semantics, and we already have the raw
// fd from the CFFileDescriptor context — going through a Stream wrapper
// just to call recv would hide the operation, not improve it.
pub extern fn recv(fd: c_int, buf: [*]u8, len: usize, flags: c_int) isize;
pub const MSG_PEEK: c_int = 0x2;
pub const MSG_DONTWAIT: c_int = 0x80;

// send(2) for the IPC reply path, which writes on a raw fd so a
// SO_SNDTIMEO expiry surfaces as error.Timeout instead of the
// programmer-bug panic std.Io maps EAGAIN to.
pub extern fn send(fd: c_int, buf: [*]const u8, len: usize, flags: c_int) isize;

// getpeereid(2): the kernel's answer to "which uid is on the other end
// of this Unix socket?". The IPC socket is mode 0666 so several local
// uids can connect, which means the uid in the hello message is a
// claim, not an identity — this is the identity.
pub extern fn getpeereid(fd: c_int, euid: *std.c.uid_t, egid: *std.c.gid_t) c_int;

// stdio handle for setvbuf — when launchd redirects our stdout/stderr
// to a file, they go block-buffered; per-event log lines then aren't
// visible until the buffer fills. We force line-buffered (or
// unbuffered) at startup so debug logs land immediately.
pub const FILE = anyopaque;
pub extern var __stderrp: *FILE;
pub extern var __stdoutp: *FILE;
pub const _IONBF: c_int = 2;
pub extern fn setvbuf(stream: *FILE, buf: ?[*]u8, mode: c_int, size: usize) c_int;
