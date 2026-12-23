//! The provider label and usable price for a launch or a live model choice.
const config = @import("config");
const provider = @import("hanu_provider");
const runtime = @import("hanu_runtime");

pub fn providerName(cfg: config.Config) []const u8 {
    return cfg.settings.providerName() orelse switch (cfg.api) {
        .responses => "Responses",
        .messages => "Messages",
        .chat_completions => |profile| switch (profile) {
            .deepseek => "DeepSeek",
            .glm => "GLM",
            .kimi => "Kimi",
        },
    };
}

pub const RunPrice = @FieldType(runtime.Options, "price");

pub fn startupPrice(api: provider.transport.Api, price: RunPrice, limits: config.Limits) error{CostUnenforceable}!RunPrice {
    if (price) |p| {
        if (!api.billsWrites() or p.cache_write != null) return p;
    }
    if (limits.hard and limits.max_cost_microusd != null) return error.CostUnenforceable;
    return null;
}
