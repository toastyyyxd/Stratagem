//! What the active io backend can do.
//!
//! A flag says the engine can use the feature, not that every backend does it
//! the same way. Backends without kernel support emulate it with user-space
//! loops over the same slab pool. `msg_ring` is informational only, the engine
//! still wakes with its eventfd.

pub const Capabilities = struct {
    pbuf_ring: bool = false,
    multishot_recv: bool = false,
    multishot_accept: bool = false,
    send_bundle: bool = false,
    msg_ring: bool = false,
    subscription_migration: bool = false,

    pub fn encode(self: Capabilities) u32 {
        var bits: u32 = 0;
        if (self.pbuf_ring) bits |= pbuf_ring_bit;
        if (self.multishot_recv) bits |= multishot_recv_bit;
        if (self.multishot_accept) bits |= multishot_accept_bit;
        if (self.send_bundle) bits |= send_bundle_bit;
        if (self.msg_ring) bits |= msg_ring_bit;
        if (self.subscription_migration) bits |= subscription_migration_bit;
        return bits;
    }

    pub fn decode(bits: u32) Capabilities {
        return .{
            .pbuf_ring = (bits & pbuf_ring_bit) != 0,
            .multishot_recv = (bits & multishot_recv_bit) != 0,
            .multishot_accept = (bits & multishot_accept_bit) != 0,
            .send_bundle = (bits & send_bundle_bit) != 0,
            .msg_ring = (bits & msg_ring_bit) != 0,
            .subscription_migration = (bits & subscription_migration_bit) != 0,
        };
    }

    const pbuf_ring_bit: u32 = 1 << 0;
    const multishot_recv_bit: u32 = 1 << 1;
    const multishot_accept_bit: u32 = 1 << 2;
    const send_bundle_bit: u32 = 1 << 3;
    const msg_ring_bit: u32 = 1 << 4;
    const subscription_migration_bit: u32 = 1 << 5;
};
