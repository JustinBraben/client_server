const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // the library, for games that depend on this package
    const lib_mod = b.addModule("client_server", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });

    // examples: `zig build run-server`, `run-client`, `run-echo`, `run-integrated`,
    // `run-prediction`
    const examples = [_]struct { name: []const u8, path: []const u8, step: []const u8, desc: []const u8 }{
        .{
            .name = "chat_server",
            .path = "examples/chat/chat_server.zig",
            .step = "run-server",
            .desc = "Run the chat example's server (args: [port])",
        },
        .{
            .name = "chat_client",
            .path = "examples/chat/chat_client.zig",
            .step = "run-client",
            .desc = "Run the chat example's client (args: [name] [host] [port])",
        },
        .{
            .name = "echo",
            .path = "examples/echo.zig",
            .step = "run-echo",
            .desc = "Run an echo server and client over UDP in one process",
        },
        .{
            .name = "integrated",
            .path = "examples/integrated.zig",
            .step = "run-integrated",
            .desc = "Run a server and a loopback client in one process, like single-player (args: [--lan])",
        },
        .{
            .name = "prediction",
            .path = "examples/prediction.zig",
            .step = "run-prediction",
            .desc = "Run client-side prediction and reconciliation over a simulated laggy link",
        },
    };
    for (examples) |example| {
        const exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(example.path),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "client_server", .module = lib_mod },
                },
            }),
        });
        b.installArtifact(exe);

        const run = b.addRunArtifact(exe);
        run.step.dependOn(b.getInstallStep());
        run.addPassthruArgs();
        b.step(example.step, example.desc).dependOn(&run.step);
    }

    // unit tests (in src/) and tests of servers and clients talking (in tests/)
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "client_server", .module = lib_mod },
            },
        }),
    });
    const test_step = b.step("test", "Run the unit and integration tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(integration_tests).step);
}
