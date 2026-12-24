const is_test = @import("builtin").is_test;

pub var testing_on: if (is_test) bool else void = if (is_test) true else {};

pub inline fn enabled() bool {
    return if (comptime is_test) testing_on else false;
}
