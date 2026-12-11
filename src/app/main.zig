pub fn main() void {}

test "app assembles frontend and runtime" {
    _ = @import("config");
    _ = @import("hanu_runtime");
    _ = @import("headless");
}
