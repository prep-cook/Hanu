test "runtime can use each data plane" {
    _ = @import("hanu_model").NodeId.root;
    _ = @import("hanu_store");
    _ = @import("hanu_provider");
    _ = @import("hanu_exec");
}
