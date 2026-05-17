const std = @import("std");
const native_libs = @import("native_libs.zig");
const perf_map = @import("perf_map.zig");

const c = @cImport({
    @cInclude("jni.h");
    @cInclude("jvmti.h");
    @cInclude("stdio.h");
    @cInclude("string.h");
    @cInclude("unistd.h");
});

// jvmtiCapabilities uses C bitfields which Zig 0.16 can't translate; define manually.
const JvmtiCapabilities = packed struct {
    can_tag_objects: u1 = 0,
    can_generate_field_modification_events: u1 = 0,
    can_generate_field_access_events: u1 = 0,
    can_get_bytecodes: u1 = 0,
    can_get_synthetic_attribute: u1 = 0,
    can_get_owned_monitor_info: u1 = 0,
    can_get_current_contended_monitor: u1 = 0,
    can_get_monitor_info: u1 = 0,
    can_pop_frame: u1 = 0,
    can_redefine_classes: u1 = 0,
    can_signal_thread: u1 = 0,
    can_get_source_file_name: u1 = 0,
    can_get_line_numbers: u1 = 0,
    can_get_source_debug_extension: u1 = 0,
    can_access_local_variables: u1 = 0,
    can_maintain_original_method_order: u1 = 0,
    can_generate_single_step_events: u1 = 0,
    can_generate_exception_events: u1 = 0,
    can_generate_frame_pop_events: u1 = 0,
    can_generate_breakpoint_events: u1 = 0,
    can_suspend: u1 = 0,
    can_redefine_any_class: u1 = 0,
    can_get_current_thread_cpu_time: u1 = 0,
    can_get_thread_cpu_time: u1 = 0,
    can_generate_method_entry_events: u1 = 0,
    can_generate_method_exit_events: u1 = 0,
    can_generate_all_class_hook_events: u1 = 0,
    can_generate_compiled_method_load_events: u1 = 0,
    can_generate_monitor_events: u1 = 0,
    can_generate_vm_object_alloc_events: u1 = 0,
    can_generate_native_method_bind_events: u1 = 0,
    can_generate_garbage_collection_events: u1 = 0,
    can_generate_object_free_events: u1 = 0,
    can_force_early_return: u1 = 0,
    can_get_owned_monitor_stack_depth_info: u1 = 0,
    can_get_constant_pool: u1 = 0,
    can_set_native_method_prefix: u1 = 0,
    can_retransform_classes: u1 = 0,
    can_retransform_any_class: u1 = 0,
    can_generate_resource_exhaustion_heap_events: u1 = 0,
    can_generate_resource_exhaustion_threads_events: u1 = 0,
    can_generate_early_vmstart: u1 = 0,
    can_generate_early_class_hook_events: u1 = 0,
    can_generate_sampled_object_alloc_events: u1 = 0,
    _pad0: u4 = 0,
    _pad1: u16 = 0,
    _pad2: u16 = 0,
    _pad3: u16 = 0,
    _pad4: u16 = 0,
    _pad5: u16 = 0,
};

var g_jvmti: [*c]c.jvmtiEnv = null;
var g_map_file: ?*perf_map.File = null;

export fn Agent_OnAttach(vm: [*c]c.JavaVM, options: [*c]u8, reserved: ?*anyopaque) c.jint {
    _ = reserved;

    const opts = if (options == null) "" else std.mem.span(@as([*:0]u8, @ptrCast(options)));
    const enable_native = hasFlag(opts, "enable-native-library");

    var output_buf: [4096]u8 = undefined;
    const output = parseOption(opts, "output", &output_buf);

    const output_z: ?[*:0]const u8 = if (output) |out| @ptrCast(out.ptr) else null;
    g_map_file = perf_map.open(output_z);
    if (g_map_file == null) {
        std.debug.print("jallsyms agent: failed to open output file\n", .{});
        return c.JNI_ERR;
    }

    const pid = c.getpid();
    perf_map.writeHeader(g_map_file, pid, opts);
    std.debug.print("jallsyms agent: started (pid {})\n", .{pid});

    var env_ptr: ?*anyopaque = null;
    const get_env_result = vm.*.*.GetEnv.?(vm, &env_ptr, c.JVMTI_VERSION_1_2);
    if (get_env_result != c.JNI_OK or env_ptr == null) {
        perf_map.writeError(g_map_file, "GetEnv failed - cannot get JVMTI environment");
        std.debug.print("jallsyms agent: GetEnv failed (code {})\n", .{get_env_result});
        perf_map.close(g_map_file);
        g_map_file = null;
        return c.JNI_ERR;
    }
    g_jvmti = @ptrCast(@alignCast(env_ptr.?));

    var caps: JvmtiCapabilities = .{};
    caps.can_generate_compiled_method_load_events = 1;

    var err = g_jvmti.*.*.AddCapabilities.?(g_jvmti, @ptrCast(&caps));
    if (err != c.JVMTI_ERROR_NONE) {
        perf_map.writeError(g_map_file, "AddCapabilities failed");
        std.debug.print("jallsyms agent: AddCapabilities failed (code {})\n", .{err});
        perf_map.close(g_map_file);
        g_map_file = null;
        return c.JNI_ERR;
    }

    std.debug.print("jallsyms: dumping symbols for PID {}\n", .{pid});

    if (enable_native) {
        std.debug.print("jallsyms: parsing native libraries...\n", .{});
        native_libs.parseNativeLibraries(g_map_file);
    }

    var callbacks: c.jvmtiEventCallbacks = std.mem.zeroes(c.jvmtiEventCallbacks);
    callbacks.CompiledMethodLoad = onCompiledMethodLoad;
    callbacks.DynamicCodeGenerated = onDynamicCodeGenerated;

    err = g_jvmti.*.*.SetEventCallbacks.?(g_jvmti, &callbacks, @as(c.jint, @intCast(@sizeOf(c.jvmtiEventCallbacks))));
    if (err != c.JVMTI_ERROR_NONE) {
        perf_map.writeError(g_map_file, "SetEventCallbacks failed");
        std.debug.print("jallsyms agent: SetEventCallbacks failed (code {})\n", .{err});
        perf_map.close(g_map_file);
        g_map_file = null;
        return c.JNI_ERR;
    }

    err = g_jvmti.*.*.SetEventNotificationMode.?(
        g_jvmti,
        c.JVMTI_ENABLE,
        c.JVMTI_EVENT_COMPILED_METHOD_LOAD,
        null,
    );
    if (err != c.JVMTI_ERROR_NONE) {
        std.debug.print("jallsyms agent: Enable CompiledMethodLoad event failed (code {})\n", .{err});
    }

    err = g_jvmti.*.*.SetEventNotificationMode.?(
        g_jvmti,
        c.JVMTI_ENABLE,
        c.JVMTI_EVENT_DYNAMIC_CODE_GENERATED,
        null,
    );
    if (err != c.JVMTI_ERROR_NONE) {
        std.debug.print("jallsyms agent: Enable DynamicCodeGenerated event failed (code {})\n", .{err});
    }

    std.debug.print("jallsyms: enumerating existing JIT methods...\n", .{});
    err = g_jvmti.*.*.GenerateEvents.?(g_jvmti, c.JVMTI_EVENT_COMPILED_METHOD_LOAD);
    if (err != c.JVMTI_ERROR_NONE) {
        std.debug.print("jallsyms agent: GenerateEvents failed (code {})\n", .{err});
    }

    perf_map.close(g_map_file);
    g_map_file = null;

    _ = g_jvmti.*.*.SetEventNotificationMode.?(
        g_jvmti,
        c.JVMTI_DISABLE,
        c.JVMTI_EVENT_COMPILED_METHOD_LOAD,
        null,
    );
    _ = g_jvmti.*.*.SetEventNotificationMode.?(
        g_jvmti,
        c.JVMTI_DISABLE,
        c.JVMTI_EVENT_DYNAMIC_CODE_GENERATED,
        null,
    );

    if (output) |out| {
        std.debug.print("jallsyms: done. Map written to {s}\n", .{out});
    } else {
        std.debug.print("jallsyms: done\n", .{});
    }
    return 0;
}

fn onCompiledMethodLoad(
    jvmti: [*c]c.jvmtiEnv,
    method: c.jmethodID,
    code_size: c.jint,
    code_addr: ?*const anyopaque,
    map_length: c.jint,
    map: [*c]const c.jvmtiAddrLocationMap,
    compile_info: ?*const anyopaque,
) callconv(.c) void {
    _ = jvmti;
    _ = map_length;
    _ = map;
    _ = compile_info;

    if (g_map_file == null or method == null or code_addr == null or code_size <= 0) return;

    var declaring_class: c.jclass = null;
    var class_name: [*c]u8 = null;
    var method_name: [*c]u8 = null;
    var method_sig: [*c]u8 = null;

    var err = g_jvmti.*.*.GetMethodDeclaringClass.?(g_jvmti, method, &declaring_class);
    if (err == c.JVMTI_ERROR_NONE and declaring_class != null) {
        _ = g_jvmti.*.*.GetClassSignature.?(g_jvmti, declaring_class, &class_name, null);
    }

    err = g_jvmti.*.*.GetMethodName.?(g_jvmti, method, &method_name, &method_sig, null);
    if (err != c.JVMTI_ERROR_NONE or method_name == null or method_name[0] == 0) {
        deallocate(class_name);
        deallocate(method_name);
        deallocate(method_sig);
        return;
    }

    var full_name: [4096]u8 = undefined;
    const rendered = renderMethodName(
        &full_name,
        if (class_name == null) null else std.mem.span(@as([*:0]u8, @ptrCast(class_name))),
        std.mem.span(@as([*:0]u8, @ptrCast(method_name))),
        if (method_sig == null) null else std.mem.span(@as([*:0]u8, @ptrCast(method_sig))),
    ) catch {
        deallocate(class_name);
        deallocate(method_name);
        deallocate(method_sig);
        return;
    };

    perf_map.write(
        g_map_file,
        @intFromPtr(code_addr.?),
        @as(u64, @intCast(code_size)),
        rendered,
    );

    deallocate(class_name);
    deallocate(method_name);
    deallocate(method_sig);
}

fn onDynamicCodeGenerated(
    jvmti: [*c]c.jvmtiEnv,
    name: [*c]const u8,
    address: ?*const anyopaque,
    length: c.jint,
) callconv(.c) void {
    _ = jvmti;
    if (g_map_file == null or name == null or address == null or length <= 0) return;
    perf_map.write(
        g_map_file,
        @intFromPtr(address.?),
        @as(u64, @intCast(length)),
        std.mem.span(@as([*:0]const u8, @ptrCast(name))),
    );
}

fn renderMethodName(
    out: []u8,
    class_name_opt: ?[]const u8,
    method_name: []const u8,
    method_sig_opt: ?[]const u8,
) ![]const u8 {
    const method_sig = method_sig_opt orelse "";

    if (class_name_opt) |class_name| {
        if (class_name.len > 1 and class_name[0] == 'L') {
            const class_body = if (class_name[class_name.len - 1] == ';')
                class_name[1 .. class_name.len - 1]
            else
                class_name[1..];

            var fixed_class: [2048]u8 = undefined;
            if (class_body.len >= fixed_class.len) return error.NameTooLong;
            @memcpy(fixed_class[0..class_body.len], class_body);
            for (fixed_class[0..class_body.len]) |*ch| {
                if (ch.* == '/') ch.* = '.';
            }
            return std.fmt.bufPrint(out, "{s}::{s}{s}", .{ fixed_class[0..class_body.len], method_name, method_sig });
        }
    }

    return std.fmt.bufPrint(out, "{s}{s}", .{ method_name, method_sig });
}

fn deallocate(ptr: [*c]u8) void {
    if (ptr != null and g_jvmti != null) {
        _ = g_jvmti.*.*.Deallocate.?(g_jvmti, @ptrCast(ptr));
    }
}

fn parseOption(options: []const u8, key: []const u8, out: []u8) ?[:0]const u8 {
    var it = std.mem.splitScalar(u8, options, ',');
    while (it.next()) |part| {
        if (part.len > key.len + 1 and
            std.mem.eql(u8, part[0..key.len], key) and
            part[key.len] == '=')
        {
            const value = part[key.len + 1 ..];
            const len = @min(value.len, out.len - 1);
            @memcpy(out[0..len], value[0..len]);
            out[len] = 0;
            return out[0..len :0];
        }
    }
    return null;
}

fn hasFlag(options: []const u8, flag: []const u8) bool {
    var it = std.mem.splitScalar(u8, options, ',');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, flag)) return true;
    }
    return false;
}
