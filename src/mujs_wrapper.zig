const std = @import("std");

pub const MuJsState = opaque {};

pub extern fn js_newstate(alloc: ?*anyopaque, actx: ?*anyopaque, flags: c_int) ?*MuJsState;
pub extern fn js_freestate(J: ?*MuJsState) void;
pub extern fn js_gc(J: ?*MuJsState, report: c_int) void;

pub extern fn js_ploadstring(J: ?*MuJsState, filename: [*:0]const u8, source: [*:0]const u8) c_int;
pub extern fn js_pcall(J: ?*MuJsState, n: c_int) c_int;

pub extern fn js_gettop(J: ?*MuJsState) c_int;
pub extern fn js_pop(J: ?*MuJsState, n: c_int) void;
pub extern fn js_copy(J: ?*MuJsState, idx: c_int) void;

pub extern fn js_pushundefined(J: ?*MuJsState) void;
pub extern fn js_pushboolean(J: ?*MuJsState, v: c_int) void;
pub extern fn js_pushnumber(J: ?*MuJsState, v: f64) void;

pub extern fn js_getlength(J: ?*MuJsState, idx: c_int) c_int;
pub extern fn js_getindex(J: ?*MuJsState, idx: c_int, i: c_int) void;

pub extern fn js_toboolean(J: ?*MuJsState, idx: c_int) c_int;
pub extern fn js_tonumber(J: ?*MuJsState, idx: c_int) f64;
pub extern fn js_tostring(J: ?*MuJsState, idx: c_int) [*:0]const u8;
pub extern fn js_trystring(J: ?*MuJsState, idx: c_int, error_msg: [*:0]const u8) [*:0]const u8;

pub extern fn js_getglobal(J: ?*MuJsState, name: [*:0]const u8) void;
pub extern fn js_setglobal(J: ?*MuJsState, name: [*:0]const u8) void;

pub extern fn js_isundefined(J: ?*MuJsState, idx: c_int) c_int;
pub extern fn js_isnull(J: ?*MuJsState, idx: c_int) c_int;
pub extern fn js_isboolean(J: ?*MuJsState, idx: c_int) c_int;
pub extern fn js_isnumber(J: ?*MuJsState, idx: c_int) c_int;
pub extern fn js_isstring(J: ?*MuJsState, idx: c_int) c_int;
pub extern fn js_isobject(J: ?*MuJsState, idx: c_int) c_int;
pub extern fn js_isarray(J: ?*MuJsState, idx: c_int) c_int;

pub const JsEvalError = error{
    InitFailed,
    CompileError,
    RuntimeError,
    UnsupportedType,
    OutOfMemory,
};

pub const OwnedValue = union(enum) {
    undefined,
    null,
    boolean: bool,
    number: f64,
    string: []u8,

    pub fn deinit(self: OwnedValue, allocator: std.mem.Allocator) void {
        switch (self) {
            .string => |s| allocator.free(s),
            else => {},
        }
    }
};

pub const JsRuntime = struct {
    state: *MuJsState,
    allocator: std.mem.Allocator,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);

        const state = js_newstate(null, null, 0) orelse return error.InitFailed;
        self.* = .{
            .state = state,
            .allocator = allocator,
        };

        return self;
    }

    pub fn deinit(self: *Self) void {
        js_freestate(self.state);
        self.allocator.destroy(self);
    }

    pub fn exec(self: *Self, source: []const u8) !void {
        try self.loadAndCall("[exec]", source);
        js_pop(self.state, 1);
    }

    pub fn evalExpression(self: *Self, expr: []const u8) !OwnedValue {
        try self.evalExpressionPush(expr);
        defer js_pop(self.state, 1);
        return self.stackToOwnedValue(-1);
    }

    pub fn evalBoolean(self: *Self, expr: []const u8) !bool {
        try self.evalExpressionPush(expr);
        defer js_pop(self.state, 1);
        return js_toboolean(self.state, -1) != 0;
    }

    pub fn evalExpressionPush(self: *Self, expr: []const u8) !void {
        const wrapped = try std.fmt.allocPrint(self.allocator, "({s})", .{expr});
        defer self.allocator.free(wrapped);
        try self.loadAndCall("[eval]", wrapped);
    }

    pub fn setGlobalValue(self: *Self, name: []const u8, value: anytype) !void {
        var js_code: std.ArrayList(u8) = .empty;
        defer js_code.deinit(self.allocator);

        try js_code.appendSlice(self.allocator, "var ");
        try js_code.appendSlice(self.allocator, name);
        try js_code.appendSlice(self.allocator, " = ");
        try serializeAny(self.allocator, &js_code, value);
        try js_code.append(self.allocator, ';');

        try self.exec(js_code.items);
    }

    pub fn setGlobalsFromStruct(self: *Self, data: anytype) !void {
        const T = @TypeOf(data);
        const info = @typeInfo(T);
        if (info != .@"struct") return;

        inline for (comptime std.meta.fieldNames(T)) |field| {
            try self.setGlobalValue(field, @field(data, field));
        }
    }

    pub fn setGlobalFromTop(self: *Self, name: []const u8) !void {
        const key_z = try self.allocator.dupeSentinel(u8, name, 0);
        defer self.allocator.free(key_z);
        js_setglobal(self.state, key_z);
    }

    pub fn setGlobalNumber(self: *Self, name: []const u8, value: usize) !void {
        const key_z = try self.allocator.dupeSentinel(u8, name, 0);
        defer self.allocator.free(key_z);
        js_pushnumber(self.state, @as(f64, @floatFromInt(value)));
        js_setglobal(self.state, key_z);
    }

    pub fn getGlobalValue(self: *Self, name: []const u8) !OwnedValue {
        const key_z = try self.allocator.dupeSentinel(u8, name, 0);
        defer self.allocator.free(key_z);

        js_getglobal(self.state, key_z);
        defer js_pop(self.state, 1);
        return self.stackToOwnedValue(-1);
    }

    pub fn isArray(self: *Self, idx: c_int) bool {
        return js_isarray(self.state, idx) != 0;
    }

    pub fn isObject(self: *Self, idx: c_int) bool {
        return js_isobject(self.state, idx) != 0;
    }

    pub fn arrayLength(self: *Self, idx: c_int) usize {
        return @intCast(js_getlength(self.state, idx));
    }

    pub fn pushIndex(self: *Self, idx: c_int, i: usize) void {
        js_getindex(self.state, idx, @intCast(i));
    }

    pub fn pop(self: *Self, count: c_int) void {
        js_pop(self.state, count);
    }

    pub fn gc(self: *Self) void {
        js_gc(self.state, 0);
    }

    fn loadAndCall(self: *Self, filename: []const u8, source: []const u8) !void {
        const filename_z = try self.allocator.dupeSentinel(u8, filename, 0);
        defer self.allocator.free(filename_z);

        const source_z = try self.allocator.dupeSentinel(u8, source, 0);
        defer self.allocator.free(source_z);

        if (js_ploadstring(self.state, filename_z, source_z) != 0) {
            _ = js_trystring(self.state, -1, "compile error");
            js_pop(self.state, 1);
            return error.CompileError;
        }

        js_pushundefined(self.state);
        if (js_pcall(self.state, 0) != 0) {
            _ = js_trystring(self.state, -1, "runtime error");
            js_pop(self.state, 1);
            return error.RuntimeError;
        }
    }

    fn stackToOwnedValue(self: *Self, idx: c_int) !OwnedValue {
        if (js_isundefined(self.state, idx) != 0) return .undefined;
        if (js_isnull(self.state, idx) != 0) return .null;
        if (js_isboolean(self.state, idx) != 0) return .{ .boolean = js_toboolean(self.state, idx) != 0 };
        if (js_isnumber(self.state, idx) != 0) return .{ .number = js_tonumber(self.state, idx) };
        if (js_isstring(self.state, idx) != 0) {
            const str = std.mem.span(js_tostring(self.state, idx));
            return .{ .string = try self.allocator.dupe(u8, str) };
        }

        if (js_isarray(self.state, idx) != 0 or js_isobject(self.state, idx) != 0) {
            const repr = std.mem.span(js_tostring(self.state, idx));
            return .{ .string = try self.allocator.dupe(u8, repr) };
        }

        return .undefined;
    }
};

fn serializeAny(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype) !void {
    const T = @TypeOf(value);

    switch (@typeInfo(T)) {
        .bool => try out.appendSlice(allocator, if (value) "true" else "false"),
        .int, .comptime_int => {
            var buf: [32]u8 = undefined;
            const formatted = try std.fmt.bufPrint(&buf, "{d}", .{value});
            try out.appendSlice(allocator, formatted);
        },
        .float, .comptime_float => {
            var buf: [64]u8 = undefined;
            const formatted = try std.fmt.bufPrint(&buf, "{d}", .{value});
            try out.appendSlice(allocator, formatted);
        },
        .optional => {
            if (value) |inner| {
                try serializeAny(allocator, out, inner);
            } else {
                try out.appendSlice(allocator, "null");
            }
        },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                try appendQuotedString(allocator, out, value);
                return;
            }
            if (ptr.size == .slice) {
                try out.append(allocator, '[');
                for (value, 0..) |item, i| {
                    if (i > 0) try out.appendSlice(allocator, ", ");
                    try serializeAny(allocator, out, item);
                }
                try out.append(allocator, ']');
                return;
            }
            if (ptr.size == .one) {
                const child_info = @typeInfo(ptr.child);
                if (child_info == .array and child_info.array.child == u8) {
                    try appendQuotedString(allocator, out, value);
                    return;
                }
                try serializeAny(allocator, out, value.*);
                return;
            }
            return error.UnsupportedType;
        },
        .array => |arr| {
            if (arr.child == u8) {
                try appendQuotedString(allocator, out, value[0..]);
                return;
            }
            try out.append(allocator, '[');
            for (value, 0..) |item, i| {
                if (i > 0) try out.appendSlice(allocator, ", ");
                try serializeAny(allocator, out, item);
            }
            try out.append(allocator, ']');
        },
        .@"struct" => {
            try out.append(allocator, '{');
            inline for (comptime std.meta.fieldNames(T), 0..) |field, i| {
                if (i > 0) try out.appendSlice(allocator, ", ");
                try appendQuotedString(allocator, out, field);
                try out.appendSlice(allocator, ": ");
                try serializeAny(allocator, out, @field(value, field));
            }
            try out.append(allocator, '}');
        },
        .@"enum" => try appendQuotedString(allocator, out, @tagName(value)),
        else => return error.UnsupportedType,
    }
}

fn appendQuotedString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '"');
    for (value) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}
