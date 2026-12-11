const std = @import("std");

const CallingConvention = std.builtin.CallingConvention;
const Signedness = std.builtin.Signedness;
const Type = std.builtin.Type;

const comptimePrint = std.fmt.comptimePrint;

const eval_branch_quota = 100_000;

pub const Self = struct {};

pub const Any = struct {};

pub fn Member(comptime name: []const u8) type {
    return struct {
        pub const __StdxContractMember = name;
    };
}

pub const Optional = struct {
    pattern: type,
};

pub fn optional(comptime pattern: type) Optional {
    return .{ .pattern = pattern };
}

pub const Condition = struct {
    description: []const u8,
    predicate: fn (comptime type) bool,
};

pub fn where(comptime description: []const u8, comptime predicate: fn (comptime type) bool) Condition {
    return .{ .description = description, .predicate = predicate };
}

pub const Range = struct {
    min: ?usize = null,
    max: ?usize = null,
};

pub const IntOptions = struct {
    signedness: ?Signedness = null,
    bits: Range = .{},
    byte_multiple: bool = false,
    target_sized: bool = true,
};

pub const ErrorSetOptions = struct {
    explicit: bool = false,
    subset_of: ?type = null,
};

pub const RuntimeValue = Contract("runtime value", .{ .layout = .{ .size = .{ .min = 1 } } });

pub fn Contract(comptime contract_name: []const u8, comptime spec: anytype) type {
    comptime validate("Contract \"" ++ contract_name ++ "\"", spec);

    return struct {
        pub const __StdxContract = void;

        pub const name = contract_name;

        pub fn check(comptime T: type) ?[]const u8 {
            return comptime checkSpec(T, spec);
        }

        pub fn require(comptime T: type) void {
            if (comptime check(T)) |detail| {
                @compileError(name ++ ": " ++ detail);
            }
        }
    };
}

pub fn Int(comptime options: IntOptions) type {
    return struct {
        pub const __StdxContract = void;
        pub const name = describeInt(options);

        pub fn check(comptime T: type) ?[]const u8 {
            if (comptime isInt(T, options)) {
                return null;
            }

            return "expected " ++ name ++ ", found " ++ @typeName(T);
        }

        pub fn require(comptime T: type) void {
            if (comptime check(T)) |detail| {
                @compileError(detail);
            }
        }
    };
}

pub fn ErrorSet(comptime options: ErrorSetOptions) type {
    return struct {
        pub const __StdxContract = void;
        pub const name = describeErrorSet(options);

        pub fn check(comptime T: type) ?[]const u8 {
            return comptime checkErrorSet(T, options, name);
        }

        pub fn require(comptime T: type) void {
            if (comptime check(T)) |detail| {
                @compileError(detail);
            }
        }
    };
}

const Mismatch = union(enum) {
    structure,
    nested: []const u8,
};

fn isContract(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__StdxContract");
}

fn isMember(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__StdxContractMember");
}

fn patternOf(comptime entry: anytype) type {
    return if (@TypeOf(entry) == Optional) entry.pattern else entry;
}

fn validate(comptime label: []const u8, comptime spec: anytype) void {
    const Spec = @TypeOf(spec);
    if (@typeInfo(Spec) != .@"struct") {
        @compileError(label ++ ": spec must be a struct literal");
    }

    for (@typeInfo(Spec).@"struct".field_names) |section| {
        const known = [_][]const u8{ "layout", "fields", "declarations", "where" };
        for (known) |candidate| {
            if (std.mem.eql(u8, section, candidate)) {
                break;
            }
        } else {
            @compileError(label ++ ": unknown section '" ++ section ++ "'");
        }
    }

    if (@hasField(Spec, "layout")) {
        validateLayout(label, spec.layout);
    }

    if (@hasField(Spec, "fields")) {
        validateMembers(label, spec.fields, false);
    }

    if (@hasField(Spec, "declarations")) {
        validateMembers(label, spec.declarations, true);
    }

    if (@hasField(Spec, "where")) {
        for (@typeInfo(@TypeOf(spec.where)).@"struct".field_types) |Entry| {
            if (Entry != Condition) {
                @compileError(label ++ ": where entries must come from contract.where");
            }
        }
    }
}

fn validateLayout(comptime label: []const u8, comptime layout: anytype) void {
    const Layout = @TypeOf(layout);

    for (@typeInfo(Layout).@"struct".field_names) |property| {
        if (!std.mem.eql(u8, property, "size") and !std.mem.eql(u8, property, "alignment")) {
            @compileError(label ++ ": unknown layout property '" ++ property ++ "'");
        }

        const Bound = @TypeOf(@field(layout, property));
        if (Bound == comptime_int or @typeInfo(Bound) == .int) {
            const value = @field(layout, property);
            if (value < 0 or value > std.math.maxInt(usize)) {
                @compileError(label ++ ": layout " ++ property ++ " must fit usize");
            }
            continue;
        }

        if (@typeInfo(Bound) != .@"struct") {
            @compileError(label ++ ": layout " ++ property ++ " must be an integer or .{ .min, .max }");
        }

        for (@typeInfo(Bound).@"struct".field_names) |limit| {
            if (!std.mem.eql(u8, limit, "min") and !std.mem.eql(u8, limit, "max")) {
                @compileError(label ++ ": unknown layout " ++ property ++ " limit '" ++ limit ++ "'");
            }
        }
    }
}

fn validateMembers(comptime label: []const u8, comptime members: anytype, comptime declarations: bool) void {
    const names = @typeInfo(@TypeOf(members)).@"struct".field_names;

    for (names, 0..) |name, index| {
        const entry = @field(members, name);
        if (@TypeOf(entry) != type and @TypeOf(entry) != Optional) {
            @compileError(label ++ ": '" ++ name ++ "' must be a type pattern or contract.optional(...)");
        }

        const earlier = if (declarations) names[0..index] else &.{};
        validatePattern(label, name, patternOf(entry), earlier);
    }
}

fn validatePattern(
    comptime label: []const u8,
    comptime owner: []const u8,
    comptime P: type,
    comptime earlier: []const []const u8,
) void {
    if (isMember(P)) {
        for (earlier) |name| {
            if (std.mem.eql(u8, name, P.__StdxContractMember)) {
                return;
            }
        }

        @compileError(label ++ ": '" ++ owner ++ "' uses Member(\"" ++ P.__StdxContractMember ++
            "\"), which must name an earlier declaration");
    }

    if (isContract(P)) {
        return;
    }

    switch (@typeInfo(P)) {
        .pointer => |pointer| validatePattern(label, owner, pointer.child, earlier),
        .optional => |info| validatePattern(label, owner, info.child, earlier),
        .error_union => |info| validatePattern(label, owner, info.payload, earlier),
        .array => |info| validatePattern(label, owner, info.child, earlier),
        .@"fn" => |info| {
            for (info.param_types) |Param| {
                if (Param) |Known| {
                    validatePattern(label, owner, Known, earlier);
                }
            }

            if (info.return_type) |Return| {
                validatePattern(label, owner, Return, earlier);
            }
        },
        else => {},
    }
}

fn checkSpec(comptime T: type, comptime spec: anytype) ?[]const u8 {
    @setEvalBranchQuota(eval_branch_quota);

    const Spec = @TypeOf(spec);

    if (@hasField(Spec, "layout")) {
        if (checkLayout(T, spec.layout)) |detail| {
            return detail;
        }
    }

    if (@hasField(Spec, "fields")) {
        if (checkFields(T, spec.fields)) |detail| {
            return detail;
        }
    }

    if (@hasField(Spec, "declarations")) {
        if (checkDeclarations(T, spec.declarations)) |detail| {
            return detail;
        }
    }

    if (@hasField(Spec, "where")) {
        inline for (spec.where) |condition| {
            if (!condition.predicate(T)) {
                return @typeName(T) ++ ": " ++ condition.description;
            }
        }
    }

    return null;
}

fn checkLayout(comptime T: type, comptime layout: anytype) ?[]const u8 {
    if (@hasField(@TypeOf(layout), "size")) {
        if (checkBound(T, "size", layout.size, @sizeOf(T))) |detail| {
            return detail;
        }
    }

    if (@hasField(@TypeOf(layout), "alignment")) {
        if (checkBound(T, "alignment", layout.alignment, @alignOf(T))) |detail| {
            return detail;
        }
    }

    return null;
}

fn checkBound(
    comptime T: type,
    comptime property: []const u8,
    comptime bound: anytype,
    comptime actual: usize,
) ?[]const u8 {
    if (@TypeOf(bound) == comptime_int or @typeInfo(@TypeOf(bound)) == .int) {
        if (actual == bound) {
            return null;
        }

        return comptimePrint("{s}: expected {s} {d}, found {d}", .{ @typeName(T), property, bound, actual });
    }

    const range: Range = .{
        .min = if (@hasField(@TypeOf(bound), "min")) bound.min else null,
        .max = if (@hasField(@TypeOf(bound), "max")) bound.max else null,
    };

    if (range.min) |min| {
        if (actual < min) {
            return comptimePrint("{s}: {s} {d} is below the minimum {d}", .{ @typeName(T), property, actual, min });
        }
    }

    if (range.max) |max| {
        if (actual > max) {
            return comptimePrint("{s}: {s} {d} exceeds the maximum {d}", .{ @typeName(T), property, actual, max });
        }
    }

    return null;
}

fn checkFields(comptime T: type, comptime fields: anytype) ?[]const u8 {
    switch (@typeInfo(T)) {
        .@"struct", .@"union" => {},
        else => return "expected a struct or union, found " ++ @typeName(T),
    }

    for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        const entry = @field(fields, name);
        const P = patternOf(entry);

        if (!@hasField(T, name)) {
            if (@TypeOf(entry) == Optional) {
                continue;
            }

            return @typeName(T) ++ " has no field " ++ name;
        }

        const Actual = @FieldType(T, name);
        if (mismatch(P, Actual, T)) |found| {
            return describe(@typeName(T) ++ "." ++ name, P, Actual, T, found);
        }
    }

    return null;
}

fn checkDeclarations(comptime T: type, comptime declarations: anytype) ?[]const u8 {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return "expected a container type, found " ++ @typeName(T),
    }

    for (@typeInfo(@TypeOf(declarations)).@"struct".field_names) |name| {
        const entry = @field(declarations, name);
        const P = patternOf(entry);

        if (!@hasDecl(T, name)) {
            if (@TypeOf(entry) == Optional) {
                continue;
            }

            return @typeName(T) ++ " is missing " ++ name ++ ": " ++ render(P, T);
        }

        if (checkDeclaration(T, name, P)) |detail| {
            return detail;
        }
    }

    return null;
}

fn checkDeclaration(comptime T: type, comptime name: []const u8, comptime P: type) ?[]const u8 {
    const path = @typeName(T) ++ "." ++ name;
    const value = @field(T, name);
    const Actual = @TypeOf(value);

    if (P == Any) {
        return null;
    }

    if (isContract(P)) {
        if (Actual != type) {
            return path ++ ": expected a type meeting " ++ P.name ++ ", found " ++ @typeName(Actual);
        }

        if (P.check(value)) |detail| {
            return path ++ ": " ++ detail;
        }

        return null;
    }

    if (Actual == comptime_int or Actual == comptime_float) {
        const Expected = if (P == Self)
            T
        else if (isMember(P))
            resolve(P, T) orelse return path ++ ": expected a declared type"
        else
            P;

        if (fits(Expected, value)) {
            return null;
        }

        return comptimePrint("{s}: expected {s}, found {d}", .{ path, render(P, T), value });
    }

    if (mismatch(P, Actual, T)) |found| {
        return describe(path, P, Actual, T, found);
    }

    return null;
}

fn fits(comptime P: type, comptime value: anytype) bool {
    return switch (@typeInfo(P)) {
        .int => @TypeOf(value) == comptime_int and value >= std.math.minInt(P) and value <= std.math.maxInt(P),
        .float, .comptime_float => true,
        .comptime_int => @TypeOf(value) == comptime_int,
        else => false,
    };
}

fn describe(
    comptime path: []const u8,
    comptime P: type,
    comptime Actual: type,
    comptime T: type,
    comptime found: Mismatch,
) []const u8 {
    return switch (found) {
        .structure => path ++ ": expected " ++ render(P, T) ++ ", found " ++ @typeName(Actual),
        .nested => |detail| path ++ ": " ++ detail,
    };
}

fn mismatch(comptime P: type, comptime Actual: type, comptime T: type) ?Mismatch {
    if (P == Self) {
        return if (Actual == T) null else .structure;
    }

    if (P == Any) {
        return null;
    }

    if (isMember(P)) {
        return if (Actual == resolve(P, T)) null else .structure;
    }

    if (isContract(P)) {
        return if (P.check(Actual)) |detail| .{ .nested = detail } else null;
    }

    const expected = @typeInfo(P);
    const actual = @typeInfo(Actual);
    if (std.meta.activeTag(expected) != std.meta.activeTag(actual)) {
        return .structure;
    }

    return switch (expected) {
        .pointer => |info| pointerMismatch(info, actual.pointer, T),
        .optional => |info| mismatch(info.child, actual.optional.child, T),
        .error_union => |info| errorUnionMismatch(info, actual.error_union, T),
        .array => |info| arrayMismatch(info, actual.array, T),
        .@"fn" => |info| functionMismatch(info, actual.@"fn", T),
        else => if (P == Actual) null else .structure,
    };
}

fn resolve(comptime P: type, comptime T: type) ?type {
    const name = P.__StdxContractMember;
    if (!@hasDecl(T, name) or @TypeOf(@field(T, name)) != type) {
        return null;
    }

    return @field(T, name);
}

fn pointerMismatch(comptime expected: Type.Pointer, comptime actual: Type.Pointer, comptime T: type) ?Mismatch {
    if (expected.size != actual.size or !std.meta.eql(expected.attrs, actual.attrs)) {
        return .structure;
    }

    if (mismatch(expected.child, actual.child, T)) |found| {
        return found;
    }

    return if (sentinelsMatch(expected, actual)) null else .structure;
}

fn arrayMismatch(comptime expected: Type.Array, comptime actual: Type.Array, comptime T: type) ?Mismatch {
    if (expected.len != actual.len) {
        return .structure;
    }

    if (mismatch(expected.child, actual.child, T)) |found| {
        return found;
    }

    return if (sentinelsMatch(expected, actual)) null else .structure;
}

fn sentinelsMatch(comptime expected: anytype, comptime actual: anytype) bool {
    const expected_ptr = expected.sentinel_ptr orelse return actual.sentinel_ptr == null;
    const actual_ptr = actual.sentinel_ptr orelse return false;
    const expected_value: *const expected.child = @ptrCast(@alignCast(expected_ptr));
    const actual_value: *const actual.child = @ptrCast(@alignCast(actual_ptr));
    return sentinelValuesMatch(expected_value.*, actual_value.*);
}

fn sentinelValuesMatch(comptime expected: anytype, comptime actual: anytype) bool {
    if (@TypeOf(expected) == @TypeOf(actual)) {
        return std.meta.eql(expected, actual);
    }

    return switch (@typeInfo(@TypeOf(expected))) {
        .optional => if (expected) |value|
            if (actual) |other| sentinelValuesMatch(value, other) else false
        else
            actual == null,
        .pointer => @intFromPtr(expected) == @intFromPtr(actual),
        else => false,
    };
}

fn errorUnionMismatch(
    comptime expected: Type.ErrorUnion,
    comptime actual: Type.ErrorUnion,
    comptime T: type,
) ?Mismatch {
    if (expected.error_set != anyerror and expected.error_set != actual.error_set) {
        return .structure;
    }

    return mismatch(expected.payload, actual.payload, T);
}

fn functionMismatch(comptime expected: Type.Fn, comptime actual: Type.Fn, comptime T: type) ?Mismatch {
    if (actual.is_generic and !allowsGeneric(expected)) {
        return .{ .nested = "expected a runtime function, found a generic function" };
    }

    if (expected.param_types.len != actual.param_types.len or
        expected.attrs.varargs != actual.attrs.varargs or
        !std.meta.eql(convention(expected.attrs.@"callconv"), convention(actual.attrs.@"callconv")))
    {
        return .structure;
    }

    for (expected.param_types, actual.param_types) |Expected, Actual| {
        if (slotMismatch(Expected, Actual, T)) |found| {
            return found;
        }
    }

    return slotMismatch(expected.return_type, actual.return_type, T);
}

fn allowsGeneric(comptime signature: Type.Fn) bool {
    for (signature.param_types) |Parameter| {
        if (Parameter == Any) {
            return true;
        }
    }

    return signature.return_type == Any;
}

fn slotMismatch(comptime Expected: ?type, comptime Actual: ?type, comptime T: type) ?Mismatch {
    const Known = Expected orelse return if (Actual == null) null else .structure;
    const Found = Actual orelse return if (Known == Any) null else .structure;

    return mismatch(Known, Found, T);
}

fn convention(comptime value: CallingConvention) CallingConvention {
    return if (value == .@"inline") .auto else value;
}

fn render(comptime P: type, comptime T: type) []const u8 {
    if (P == Self) {
        return @typeName(T);
    }

    if (P == Any) {
        return "anytype";
    }

    if (isMember(P)) {
        const Resolved = resolve(P, T) orelse return @typeName(T) ++ "." ++ P.__StdxContractMember;
        return @typeName(Resolved);
    }

    if (isContract(P)) {
        return P.name;
    }

    return switch (@typeInfo(P)) {
        .pointer => |info| renderPointer(info, T),
        .optional => |info| "?" ++ render(info.child, T),
        .error_union => |info| @typeName(info.error_set) ++ "!" ++ render(info.payload, T),
        .array => |info| comptimePrint("[{d}]", .{info.len}) ++ render(info.child, T),
        .@"fn" => |info| renderFunction(info, T),
        else => @typeName(P),
    };
}

fn renderPointer(comptime info: Type.Pointer, comptime T: type) []const u8 {
    const size = switch (info.size) {
        .one => "*",
        .many => "[*]",
        .slice => "[]",
        .c => "[*c]",
    };

    const alignment = if (info.attrs.@"align") |value| comptimePrint("align({d}) ", .{value}) else "";
    const qualifiers = (if (info.attrs.@"const") "const " else "") ++ (if (info.attrs.@"volatile") "volatile " else "");

    return size ++ alignment ++ qualifiers ++ render(info.child, T);
}

fn renderFunction(comptime info: Type.Fn, comptime T: type) []const u8 {
    var params: []const u8 = "";
    for (info.param_types, 0..) |Param, index| {
        const separator = if (index == 0) "" else ", ";
        params = params ++ separator ++ (if (Param) |Known| render(Known, T) else "anytype");
    }

    const value = convention(info.attrs.@"callconv");
    const calling = if (value == .auto) "" else " callconv(." ++ @tagName(value) ++ ")";
    const result = if (info.return_type) |Return| render(Return, T) else "anytype";

    return "fn (" ++ params ++ ")" ++ calling ++ " " ++ result;
}

fn isInt(comptime T: type, comptime options: IntOptions) bool {
    const info = switch (@typeInfo(T)) {
        .int => |info| info,
        else => return false,
    };

    if (options.signedness) |signedness| {
        if (info.signedness != signedness) {
            return false;
        }
    }

    if (options.bits.min) |min| {
        if (info.bits < min) {
            return false;
        }
    }

    if (options.bits.max) |max| {
        if (info.bits > max) {
            return false;
        }
    }

    if (options.byte_multiple and info.bits % 8 != 0) {
        return false;
    }

    return options.target_sized or (T != usize and T != isize);
}

fn describeInt(comptime options: IntOptions) []const u8 {
    const base = if (options.signedness) |signedness| switch (signedness) {
        .signed => "signed integer",
        .unsigned => "unsigned integer",
    } else "integer";

    const bits = if (options.bits.min) |min|
        if (options.bits.max) |max|
            if (min == max)
                comptimePrint(" of {d} bits", .{min})
            else
                comptimePrint(" of {d} to {d} bits", .{ min, max })
        else
            comptimePrint(" of at least {d} bits", .{min})
    else if (options.bits.max) |max|
        comptimePrint(" of at most {d} bits", .{max})
    else
        "";

    const multiple = if (options.byte_multiple) ", a multiple of 8 bits" else "";
    const target = if (options.target_sized) "" else ", not usize or isize";

    return base ++ bits ++ multiple ++ target;
}

fn describeErrorSet(comptime options: ErrorSetOptions) []const u8 {
    const base = if (options.explicit) "explicit error set" else "error set";
    const within = if (options.subset_of) |Superset| " within " ++ @typeName(Superset) else "";

    return base ++ within;
}

fn checkErrorSet(comptime T: type, comptime options: ErrorSetOptions, comptime name: []const u8) ?[]const u8 {
    @setEvalBranchQuota(eval_branch_quota);

    const info = switch (@typeInfo(T)) {
        .error_set => |info| info,
        else => return "expected " ++ name ++ ", found " ++ @typeName(T),
    };

    const Superset = options.subset_of orelse anyerror;
    const errors = info.error_names orelse {
        if (options.explicit or Superset != anyerror) {
            return "expected " ++ name ++ ", found " ++ @typeName(T);
        }

        return null;
    };

    const allowed = @typeInfo(Superset).error_set.error_names orelse return null;
    for (errors) |candidate| {
        for (allowed) |permitted| {
            if (std.mem.eql(u8, candidate, permitted)) {
                break;
            }
        } else {
            return @typeName(T) ++ ": error." ++ candidate ++ " is not in " ++ @typeName(Superset);
        }
    }

    return null;
}

pub const unit = struct {
    const testing = std.testing;

    fn expectPass(comptime C: type, comptime T: type) !void {
        try testing.expectEqual(@as(?[]const u8, null), comptime C.check(T));
    }

    fn expectDetail(comptime C: type, comptime T: type, comptime expected: []const u8) !void {
        const detail = comptime C.check(T) orelse return error.TestUnexpectedPass;
        try testing.expectEqualStrings(expected, detail);
    }

    const ReaderContract = Contract("reader", .{ .declarations = .{
        .init = fn (u64) anyerror!Self,
        .read = fn (*const Self) u64,
        .reset = fn (*Self) void,
        .limit = u8,
        .sleep = optional(fn (*Self, u64) void),
    } });

    const Valid = struct {
        value: u64,

        pub const limit = 255;

        pub fn init(value: u64) error{Invalid}!Valid {
            return .{ .value = value };
        }

        pub fn read(self: *const Valid) u64 {
            return self.value;
        }

        pub fn reset(self: *Valid) void {
            self.value = 0;
        }
    };

    test "declarations match methods, functions, and constants exactly" {
        try expectPass(ReaderContract, Valid);

        const MutableRead = struct {
            pub const limit: u8 = 1;
            pub fn init(_: u64) !@This() {
                return .{};
            }
            pub fn read(_: *@This()) u64 {
                return 0;
            }
            pub fn reset(_: *@This()) void {}
        };
        const name = @typeName(MutableRead);
        try expectDetail(
            ReaderContract,
            MutableRead,
            name ++ ".read: expected fn (*const " ++ name ++ ") u64, found fn (*" ++ name ++ ") u64",
        );

        const Missing = struct {};
        const missing = @typeName(Missing);
        try expectDetail(ReaderContract, Missing, missing ++ " is missing init: fn (u64) anyerror!" ++ missing);
        try expectDetail(ReaderContract, u32, "expected a container type, found u32");
    }

    test "optional declarations may be absent but must match when present" {
        const Sleeper = struct {
            pub const limit = 1;
            pub fn init(_: u64) anyerror!@This() {
                return .{};
            }
            pub fn read(_: *const @This()) u64 {
                return 0;
            }
            pub fn reset(_: *@This()) void {}
            pub fn sleep(_: *@This(), _: u32) void {}
        };
        const name = @typeName(Sleeper);

        try expectDetail(
            ReaderContract,
            Sleeper,
            name ++ ".sleep: expected fn (*" ++ name ++ ", u64) void, found fn (*" ++ name ++ ", u32) void",
        );
    }

    test "untyped constants must fit the declared type and typed constants must match it" {
        const LimitHolderContract = Contract("limit holder", .{ .declarations = .{ .limit = u8 } });

        const Fitting = struct {
            pub const limit = 255;
        };
        const Large = struct {
            pub const limit = 256;
        };
        const Wide = struct {
            pub const limit: u16 = 1;
        };

        try expectPass(LimitHolderContract, Fitting);
        try expectDetail(LimitHolderContract, Large, @typeName(Large) ++ ".limit: expected u8, found 256");
        try expectDetail(LimitHolderContract, Wide, @typeName(Wide) ++ ".limit: expected u8, found u16");
    }

    test "anyerror matches any error set while payloads stay exact" {
        const InitializerContract = Contract("initializer", .{ .declarations = .{ .init = fn () anyerror!Self } });

        const Inferred = struct {
            pub fn init() !@This() {
                return .{};
            }
        };
        const Exact = struct {
            pub fn init() anyerror!@This() {
                return .{};
            }
        };
        const Payload = struct {
            pub fn init() error{Busy}!u8 {
                return 0;
            }
        };

        try expectPass(InitializerContract, Inferred);
        try expectPass(InitializerContract, Exact);
        try expectDetail(
            InitializerContract,
            Payload,
            @typeName(Payload) ++ ".init: expected fn () anyerror!" ++ @typeName(Payload) ++
                ", found fn () error{Busy}!u8",
        );
    }

    test "Any parameters accept anytype while concrete parameters reject it" {
        const WaiterContract = Contract("waiter", .{ .declarations = .{ .wait = fn (*Self, Any) void } });
        const ExactWaiterContract = Contract("exact waiter", .{ .declarations = .{ .wait = fn (*Self, u32) void } });

        const Generic = struct {
            pub fn wait(_: *@This(), _: anytype) void {}
        };
        const Concrete = struct {
            pub fn wait(_: *@This(), _: u32) void {}
        };

        try expectPass(WaiterContract, Generic);
        try expectPass(WaiterContract, Concrete);
        try expectPass(ExactWaiterContract, Concrete);
        try testing.expect(comptime ExactWaiterContract.check(Generic) != null);
    }

    test "inline functions match the default calling convention and others do not" {
        const StepperContract = Contract("stepper", .{ .declarations = .{ .step = fn (u64) u64 } });

        const Inline = struct {
            pub inline fn step(value: u64) u64 {
                return value + 1;
            }
        };
        const Foreign = struct {
            pub fn step(value: u64) callconv(.c) u64 {
                return value + 1;
            }
        };

        try expectPass(StepperContract, Inline);
        try expectDetail(
            StepperContract,
            Foreign,
            @typeName(Foreign) ++ ".step: expected fn (u64) u64, found fn (u64) callconv(.c) u64",
        );
    }

    const AddressContract = Contract("address", .{ .declarations = .{
        .Int = Int(.{ .signedness = .unsigned }),
        .from = fn (Member("Int")) Self,
        .raw = fn (Self) Member("Int"),
    } });

    test "member placeholders resolve to earlier declarations" {
        const Page = struct {
            value: u64,

            pub const Int = u64;
            pub fn from(value: u64) @This() {
                return .{ .value = value };
            }
            pub fn raw(self: @This()) u64 {
                return self.value;
            }
        };
        const Narrow = struct {
            pub const Int = u64;
            pub fn from(_: u64) @This() {
                return .{};
            }
            pub fn raw(_: @This()) u32 {
                return 0;
            }
        };

        try expectPass(AddressContract, Page);

        const name = @typeName(Narrow);
        const expected = name ++ ".raw: expected fn (" ++ name ++ ") u64, found fn (" ++ name ++ ") u32";
        try expectDetail(AddressContract, Narrow, expected);
    }

    test "contract declarations require a type that meets the nested contract" {
        const Signed = struct {
            pub const Int = i32;
        };
        const Value = struct {
            pub const Int = 4;
        };

        try expectDetail(AddressContract, Signed, @typeName(Signed) ++ ".Int: expected unsigned integer, found i32");
        const value = @typeName(Value) ++ ".Int: expected a type meeting unsigned integer, found comptime_int";
        try expectDetail(AddressContract, Value, value);
    }

    const NodeContract = Contract("node", .{ .fields = .{
        .next = ?*Self,
        .key = u64,
        .tag = optional(u8),
    } });

    test "fields match exact types and optional fields may be absent" {
        const Plain = struct { next: ?*@This(), key: u64 };
        const Tagged = struct { next: ?*@This(), key: u64, tag: u8 };
        const WrongTag = struct { next: ?*@This(), key: u64, tag: u16 };
        const Keyless = struct { next: ?*@This() };
        const Required = struct { next: *@This(), key: u64 };

        try expectPass(NodeContract, Plain);
        try expectPass(NodeContract, Tagged);
        try expectDetail(NodeContract, WrongTag, @typeName(WrongTag) ++ ".tag: expected u8, found u16");
        try expectDetail(NodeContract, Keyless, @typeName(Keyless) ++ " has no field key");

        const name = @typeName(Required);
        try expectDetail(NodeContract, Required, name ++ ".next: expected ?*" ++ name ++ ", found *" ++ name);
        try expectDetail(NodeContract, u8, "expected a struct or union, found u8");
    }

    test "layout checks exact values and ranges before other sections" {
        const ExactLayoutContract = Contract("exact layout", .{ .layout = .{ .size = 8, .alignment = 8 } });
        const BoundedLayoutContract = Contract("bounded layout", .{
            .layout = .{ .size = .{ .min = 2, .max = 4 }, .alignment = .{ .max = 2 } },
            .declarations = .{ .missing = Any },
        });

        try expectPass(ExactLayoutContract, u64);
        try expectDetail(ExactLayoutContract, u32, "u32: expected size 8, found 4");
        const Pair = extern struct { a: u32, b: u32 };
        try expectDetail(ExactLayoutContract, Pair, @typeName(Pair) ++ ": expected alignment 8, found 4");
        try expectDetail(BoundedLayoutContract, u8, "u8: size 1 is below the minimum 2");
        try expectDetail(BoundedLayoutContract, u64, "u64: size 8 exceeds the maximum 4");
        try expectDetail(BoundedLayoutContract, u32, "u32: alignment 4 exceeds the maximum 2");
        try expectDetail(BoundedLayoutContract, u16, "expected a container type, found u16");
    }

    test "integer contracts describe and enforce every option" {
        const Unsigned = Int(.{ .signedness = .unsigned, .bits = .{ .min = 1, .max = 64 } });
        const Bytes = Int(.{ .bits = .{ .min = 8 }, .byte_multiple = true, .target_sized = false });

        try expectPass(Unsigned, u1);
        try expectPass(Unsigned, usize);
        try expectDetail(Unsigned, u0, "expected unsigned integer of 1 to 64 bits, found u0");
        try expectDetail(Unsigned, i8, "expected unsigned integer of 1 to 64 bits, found i8");
        try expectDetail(Unsigned, u65, "expected unsigned integer of 1 to 64 bits, found u65");

        const bytes = "integer of at least 8 bits, a multiple of 8 bits, not usize or isize";
        try expectPass(Bytes, i24);
        try expectDetail(Bytes, u12, "expected " ++ bytes ++ ", found u12");
        try expectDetail(Bytes, usize, "expected " ++ bytes ++ ", found usize");
        try expectDetail(Bytes, f32, "expected " ++ bytes ++ ", found f32");
    }

    test "error set contracts enforce explicit sets and subsets" {
        const Allowed = error{ Busy, OutOfMemory };
        const Explicit = ErrorSet(.{ .explicit = true });
        const Within = ErrorSet(.{ .subset_of = Allowed });

        try expectPass(ErrorSet(.{}), anyerror);
        try expectPass(Explicit, error{Busy});
        try expectDetail(Explicit, anyerror, "expected explicit error set, found anyerror");
        try expectDetail(Explicit, u8, "expected explicit error set, found u8");

        try expectPass(Within, error{Busy});
        const closed = "error{Busy,Closed}: error.Closed is not in " ++ @typeName(Allowed);
        try expectDetail(Within, error{ Busy, Closed }, closed);
        try expectDetail(Within, anyerror, "expected error set within " ++ @typeName(Allowed) ++ ", found anyerror");
    }

    test "runtime values reject zero-size types" {
        try expectPass(RuntimeValue, u8);
        try expectDetail(RuntimeValue, void, "void: size 0 is below the minimum 1");
        try expectDetail(RuntimeValue, u0, "u0: size 0 is below the minimum 1");
    }

    fn numeric(comptime T: type) bool {
        for (@typeInfo(T).@"struct".field_types) |Field| {
            if (@typeInfo(Field) != .int) {
                return false;
            }
        }

        return true;
    }

    test "where conditions report their description through signature patterns" {
        const MetricsContract = Contract("metrics", .{ .where = .{where("fields must be integers", numeric)} });
        const ReporterContract = Contract("reporter", .{ .declarations = .{
            .metrics = optional(fn (*const Self) MetricsContract),
        } });

        const Counted = struct {
            pub fn metrics(_: *const @This()) struct { count: u64 } {
                return .{ .count = 0 };
            }
        };
        const Named = struct {
            pub const Stats = struct { label: []const u8 };
            pub fn metrics(_: *const @This()) Stats {
                return .{ .label = "" };
            }
        };

        try expectPass(ReporterContract, Counted);
        try expectPass(ReporterContract, struct {});
        try expectDetail(
            ReporterContract,
            Named,
            @typeName(Named) ++ ".metrics: " ++ @typeName(Named.Stats) ++ ": fields must be integers",
        );
    }

    test "pointer and array sentinels must match in presence and value" {
        inline for (.{
            .{ [:0]const u8, [:0]const u8, true },
            .{ [:0]const u8, [:1]const u8, false },
            .{ [:0]const u8, []const u8, false },
            .{ []const u8, [:0]const u8, false },
            .{ [2:0]u8, [2:0]u8, true },
            .{ [2:0]u8, [2:1]u8, false },
            .{ [2:0]u8, [2]u8, false },
            .{ [2]u8, [2:0]u8, false },
        }) |case| {
            const C = Contract("sentinel", .{ .fields = .{ .value = case[0] } });
            const Actual = struct { value: case[1] };
            try testing.expectEqual(case[2], comptime C.check(Actual) == null);
        }

        const LinkContract = Contract("link", .{ .fields = .{ .next = ?*Self } });
        const Node = struct { next: ?*@This() };
        try expectPass(LinkContract, Node);
    }

    test "concrete signatures reject comptime parameters" {
        const HashContract = Contract("hash context", .{ .declarations = .{
            .hash = fn (Self, u64) u64,
        } });
        const Generic = struct {
            pub fn hash(_: @This(), comptime key: u64) u64 {
                return key;
            }
        };

        try testing.expectEqualStrings(
            @typeName(Generic) ++ ".hash: expected a runtime function, found a generic function",
            comptime HashContract.check(Generic).?,
        );
    }

    test "untyped constants use the resolved member type" {
        const LimitContract = Contract("limit", .{ .declarations = .{
            .Int = Int(.{}),
            .limit = Member("Int"),
        } });
        const Fits = struct {
            pub const Int = u8;
            pub const limit = 255;
        };
        const Overflow = struct {
            pub const Int = u8;
            pub const limit = 256;
        };
        const Typed = struct {
            pub const Int = u8;
            pub const limit: u8 = 255;
        };

        try expectPass(LimitContract, Fits);
        try expectPass(LimitContract, Typed);
        try expectDetail(LimitContract, Overflow, @typeName(Overflow) ++ ".limit: expected u8, found 256");
    }

    test "sentinels match through Self element patterns" {
        const ChildrenContract = Contract("children", .{ .fields = .{
            .slice = [:null]?*Self,
            .array = [2:null]?*Self,
        } });
        const Node = struct {
            slice: [:null]?*@This(),
            array: [2:null]?*@This(),
        };

        try expectPass(ChildrenContract, Node);
    }

    test "typed exact size and alignment bounds" {
        const ExactContract = Contract("exact layout", .{ .layout = .{
            .size = @as(usize, 8),
            .alignment = @as(u16, 8),
        } });
        const Eight = struct { value: u64 align(8) };
        const Sixteen = struct { value: u128 align(8) };
        const Unaligned = struct { value: [8]u8 };

        try expectPass(ExactContract, Eight);
        try expectDetail(ExactContract, Sixteen, @typeName(Sixteen) ++ ": expected size 8, found 16");
        try expectDetail(ExactContract, Unaligned, @typeName(Unaligned) ++ ": expected alignment 8, found 1");
    }

    test "identical structural patterns still resolve Self" {
        const LinkContract = Contract("link", .{ .fields = .{
            .next = ?*Self,
        } });
        const Wrong = struct { next: ?*Self };
        const Correct = struct { next: ?*@This() };

        try expectDetail(
            LinkContract,
            Wrong,
            @typeName(Wrong) ++ ".next: expected ?*" ++ @typeName(Wrong) ++
                ", found " ++ @typeName(?*Self),
        );
        try expectPass(LinkContract, Correct);
    }

    test "a contract type must satisfy its own pattern" {
        const UnsignedContract = Int(.{ .signedness = .unsigned });
        const ValueContract = Contract("value", .{ .fields = .{
            .value = UnsignedContract,
        } });
        const Wrong = struct { value: UnsignedContract };
        const Correct = struct { value: u32 };

        try expectDetail(
            ValueContract,
            Wrong,
            @typeName(Wrong) ++ ".value: expected unsigned integer, found " ++
                @typeName(UnsignedContract),
        );
        try expectPass(ValueContract, Correct);
    }
};
