//! Boolean definitions have dense, binding-local indices. A definition
//! is a comparison, a block parameter, or a strict boolean selection.
//! None of these indices is a scalar expression ID.
// At most one definition per instruction plus one per two input slots.
// The block builder checks both bounds at compile time.
pub const Id = u16;

pub const Predicate = union(enum) {
    known: bool,
    positive: Id,
    negative: Id,

    pub fn negate(self: Predicate) Predicate {
        return switch (self) {
            .known => |v| .{ .known = !v },
            .positive => |id| .{ .negative = id },
            .negative => |id| .{ .positive = id },
        };
    }

    /// Apply the polarity of a reference to its definition's truth value.
    fn project(self: Predicate, answer: bool) bool {
        return answer == (self == .positive);
    }

    fn assume(self: Predicate, id: Id, answer: bool) Predicate {
        return switch (self) {
            .known => self,
            .positive, .negative => |key| if (key == id) .{ .known = self.project(answer) } else self,
        };
    }

    /// Read through a path's facts without changing the definition or
    /// any of its aliases. Missing proof stays unknown under negation.
    pub fn refine(self: Predicate, facts: anytype) Predicate {
        return switch (self) {
            .known => self,
            .positive, .negative => |id| self.assume(id, facts.get(id) orelse return self),
        };
    }

    pub fn result(self: Predicate, values: []const ?bool) ?bool {
        return switch (self) {
            .known => |v| v,
            .positive, .negative => |id| self.project(values[id] orelse return null),
        };
    }

    /// Both operands have already executed. Equality chooses the right
    /// operand or its inverse. Keep a single positive condition.
    pub fn equality(lhs: Predicate, rhs: Predicate, equal: bool) union(enum) { value: Predicate, select: Select } {
        const right = if (equal) rhs else rhs.negate();
        if (lhs == .known) return .{ .value = if (lhs.known) right else right.negate() };
        if (right == .known) return .{ .value = if (right.known) lhs else lhs.negate() };
        const when_true = if (lhs == .positive) right else right.negate();
        const id = lhs.ref();
        const same = when_true.assume(id, true);
        if (same == .known) return .{ .value = same };
        return .{ .select = .{ .test_id = id, .operand = when_true.ref(), .positive = when_true == .positive } };
    }

    pub fn ref(self: Predicate) Id {
        return switch (self) {
            .positive, .negative => |id| id,
            .known => unreachable,
        };
    }
};

/// A boolean equality has complementary arms. Short-circuit operators
/// instead enter distinct basic blocks, with a parameter at their join.
pub const Select = struct {
    test_id: Id,
    operand: Id,
    positive: bool,

    pub fn result(self: Select, values: []const ?bool) ?bool {
        const answer = values[self.test_id] orelse return null;
        const other = values[self.operand] orelse return null;
        return (other == answer) == self.positive;
    }
};
