const Case = @import("invalid.zig").Case;

pub const cases = [_]Case{
    .{ .source = "axis_on(path((0,0),(0,0)))", .expected = "one nonempty contour" },
    .{ .source = "axis_on(path((0,0),(20,0)),side:\"top\")", .expected = "axis_on side" },
    .{ .source = "axis_on(path((0,0),(20,0)),tick_orientation:\"diagonal\")", .expected = "unknown tick orientation" },
    .{ .source = "axis_on(path((0,0),(20,0)),Scale(kind:\"category\"))", .expected = "explicit values" },
    .{ .source = "add_panel(f,PolarPanel(sweep:0deg));render(f)", .expected = "polar sweep" },
    .{ .source = "add_panel(f,PolarPanel(sweep:365deg));render(f)", .expected = "polar sweep" },
    .{ .source = "add_panel(f,PolarPanel(r:Scale(limits:[0,10],breaks:[[2,5]])));render(f)", .expected = "scale breaks" },
    .{ .source = "p:=add_panel(f,PolarPanel());insert(p,Axis(\"top\",p.theta))", .expected = "theta or r" },
    .{ .source = "p:=add_panel(f,PolarPanel());f.grids+=[Grid(x:p.theta,ticks:Ticks(),across:[p])];render(f)", .expected = "theta or r" },
    .{ .source = "add_panel(f,PolarPanel(layers:[Bar([1],[1])]));render(f)", .expected = "unsupported polar layer" },
    .{ .source = "add_panel(f,RadarPanel([1,2]));render(f)", .expected = "at least three" },
    .{ .source = "add_panel(f,RadarPanel([1,2,2]));render(f)", .expected = "unique" },
    .{ .source = "add_panel(f,RadarPanel([1,2,3],scales:[Scale()]));render(f)", .expected = "one scale per category" },
    .{ .source = "add_panel(f,RadarPanel([1,2,3],layers:[Radar([1,2])]));render(f)", .expected = "values must match" },
    .{ .source = "p:=add_panel(f);insert(p,Radar([1,2,3]));render(f)", .expected = "Radar requires a radar panel" },
    .{ .source = "p:=add_panel(f,RadarPanel([1,2,3]));add_panel(f,RadarPanel([2,1,3],theta:p.theta,cell:(0,1)));render(f)", .expected = "same ordered categories" },
    .{ .source = "p:=add_panel(f,PolarPanel());insert(p,Axis(\"theta\",p.theta,at:0));render(f)", .expected = "positive physical radius" },
};
