const std = @import("std");

const EmbedStep = struct {
    step: std.Build.Step,
    agent_lazy_path: std.Build.LazyPath,
    output_name: []const u8,
    generated_file: std.Build.GeneratedFile,

    fn create(owner: *std.Build, agent_lazy_path: std.Build.LazyPath, output_name: []const u8) *EmbedStep {
        const self = owner.allocator.create(EmbedStep) catch @panic("OOM");
        self.* = .{
            .step = std.Build.Step.init(.{
                .id = .custom,
                .name = "generate agent_embed.zig",
                .owner = owner,
                .makeFn = make,
            }),
            .agent_lazy_path = agent_lazy_path,
            .output_name = output_name,
            .generated_file = .{ .step = undefined, .path = null },
        };
        self.generated_file.step = &self.step;
        return self;
    }

    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) !void {
        const self: *EmbedStep = @fieldParentPtr("step", step);
        const io = self.step.owner.graph.io;

        const cache_path = try self.agent_lazy_path.getPath4(self.step.owner, &self.step);
        const data = try cache_path.root_dir.handle.readFileAlloc(io, cache_path.sub_path, options.gpa, .limited(100 * 1024 * 1024));
        defer options.gpa.free(data);

        const output_path = try std.fs.path.join(options.gpa, &.{
            self.step.owner.cache_root.path orelse ".",
            self.output_name,
        });
        var out_file = try self.step.owner.cache_root.handle.createFile(io, self.output_name, .{});
        defer out_file.close(io);

        var out_buf: [8192]u8 = undefined;
        var writer = out_file.writer(io, &out_buf);

        try std.Io.Writer.writeAll(&writer.interface, "pub const data: []const u8 = &.{\n");
        for (data, 0..) |byte, i| {
            if (i % 32 == 0) try std.Io.Writer.writeAll(&writer.interface, "    ");
            var fmt_buf: [16]u8 = undefined;
            const s = try std.fmt.bufPrint(&fmt_buf, "{},", .{byte});
            try std.Io.Writer.writeAll(&writer.interface, s);
            if (i % 32 == 31 or i == data.len - 1) try std.Io.Writer.writeAll(&writer.interface, "\n");
        }
        try std.Io.Writer.writeAll(&writer.interface, "};\n");
        try writer.flush();

        self.generated_file.path = output_path;
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const static_build = b.option(bool, "static", "Embed agent .so into the binary for single-file deployment") orelse false;

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.linkSystemLibrary("pthread", .{});

    const agent_mod = b.createModule(.{
        .root_source_file = b.path("src/agent.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    agent_mod.linkSystemLibrary("pthread", .{});
    agent_mod.linkSystemLibrary("dl", .{});
    agent_mod.linkSystemLibrary("stdc++", .{});
    addJdkIncludes(b, agent_mod, target);

    const agent = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "jallsyms",
        .root_module = agent_mod,
    });

    const opts = b.addOptions();
    opts.addOption(bool, "static_build", static_build);
    exe_mod.addOptions("build_opts", opts);

    if (static_build) {
        const embed_step = EmbedStep.create(b, agent.getEmittedBin(), "agent_embed.zig");
        embed_step.step.dependOn(&agent.step);

        const embed_mod = b.createModule(.{
            .root_source_file = .{ .generated = .{ .file = &embed_step.generated_file } },
        });
        exe_mod.addImport("agent_embed", embed_mod);

        const exe = b.addExecutable(.{
            .name = "jallsyms",
            .root_module = exe_mod,
        });
        exe.step.dependOn(&embed_step.step);
        b.installArtifact(exe);
    } else {
        b.installArtifact(agent);

        const exe = b.addExecutable(.{
            .name = "jallsyms",
            .root_module = exe_mod,
        });
        b.installArtifact(exe);
    }

    const check = b.step("check", "Build jallsyms CLI and JVMTI agent");
    check.dependOn(b.default_step);
}

fn addJdkIncludes(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const os_tag = target.result.os.tag;
    const os_dir = switch (os_tag) {
        .linux => "linux",
        .macos, .ios, .watchos, .tvos => "darwin",
        .windows => "win32",
        else => @panic("unsupported OS for JDK includes"),
    };

    const arch = @tagName(target.result.cpu.arch);
    const jdk_plat = b.fmt("{s}_{s}", .{ os_dir, arch });

    const local_path = b.pathJoin(&.{ "include", jdk_plat });
    if (hasFile(b, b.pathJoin(&.{ local_path, "jvmti.h" }))) {
        module.addSystemIncludePath(b.path(local_path));
        return;
    }

    const jdk_root = findJdkRoot(b) orelse {
        @panic("jvmti.h not found. Pass -Djdk=/path/to/jdk, set JAVA_HOME, install a JDK under /usr/lib/jvm, or provide include/<os>_<arch>/jvmti.h");
    };

    module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ jdk_root, "include" }) });
    module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ jdk_root, "include", jdk_plat }) });
}

fn findJdkRoot(b: *std.Build) ?[]const u8 {
    if (b.option([]const u8, "jdk", "JDK root containing include/jvmti.h")) |root| {
        if (hasJvmti(b, root)) return root;
        @panic("-Djdk does not contain include/jvmti.h");
    }

    if (b.graph.environ_map.get("JAVA_HOME")) |root| {
        if (hasJvmti(b, root)) return root;
    }

    const dir = std.Io.Dir.openDirAbsolute(b.graph.io, "/usr/lib/jvm", .{ .iterate = true }) catch return null;
    defer std.Io.Dir.close(dir, b.graph.io);

    var iter = std.Io.Dir.iterate(dir);
    while (iter.next(b.graph.io) catch return null) |entry| {
        if (entry.kind != .directory) continue;
        const root = b.pathJoin(&.{ "/usr/lib/jvm", entry.name });
        if (hasJvmti(b, root)) return root;
    }

    return null;
}

fn hasJvmti(b: *std.Build, root: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/include/jvmti.h", .{root}) catch return false;

    if (std.fs.path.isAbsolute(path)) {
        return hasFile(b, path);
    }

    return hasFile(b, path);
}

fn hasFile(b: *std.Build, path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.accessAbsolute(b.graph.io, path, .{}) catch return false;
    } else {
        std.Io.Dir.access(std.Io.Dir.cwd(), b.graph.io, path, .{}) catch return false;
    }
    return true;
}
