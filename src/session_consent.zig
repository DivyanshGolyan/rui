pub const Choice = @import("mutation_answer.zig").PermissionDecision;
pub const Decision = struct { action: u64, choice: Choice };
pub const Outcome = union(enum) { decision: Decision, preview_limit };
pub const Row = enum { draft, selector };
