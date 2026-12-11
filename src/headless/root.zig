test "headless compiles with only domain, runtime and terminal protocol" {
    _ = @import("hanu_model").NodeId.root;
    _ = @import("hanu_runtime");
    _ = @import("term_proto");
}
