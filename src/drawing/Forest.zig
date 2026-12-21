//! Disjoint sets in a single array. Negative entries are root sizes.
const Forest = @This();
links: []i32,

pub fn init(buffer: []i32) Forest {
    @memset(buffer, -1);
    return .{ .links = buffer };
}

pub fn root(self: Forest, item: u32) u32 {
    var i = item;
    while (self.links[i] >= 0) {
        const parent: u32 = @intCast(self.links[i]);
        if (self.links[parent] < 0) return parent;
        self.links[i] = self.links[parent];
        i = @intCast(self.links[i]);
    }
    return i;
}

pub fn join(self: Forest, x: u32, y: u32) bool {
    const i = self.root(x);
    const j = self.root(y);
    if (i == j) return false;
    const a, const b = if (self.links[i] <= self.links[j]) .{ i, j } else .{ j, i };
    self.links[a] += self.links[b];
    self.links[b] = @intCast(a);
    return true;
}
