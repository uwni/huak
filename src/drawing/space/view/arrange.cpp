// Arranging the images: where their curves meet, the edges and layers they
// bound, and the view's arcs.
#include "../view.hxx"

namespace {
// The points of the image where the curves of the tools on faces end in
// space, each with how far from it the curves that end there may pass: the
// tolerance of the vertex there, on an edge of the face or where the curve
// goes on as another, which the images alone do not tell. Points whose
// images coincide are one point of the image. Where else images meet, the
// arrangement finds in the plane: a curve that crosses a curve along which
// its face folds over shows touching it there.
std::vector<Meeting> meetingsOf(HuakView *view, const size_t *tools, size_t count) {
  std::vector<Meeting> meetings;
  // A point in space where curves meet, with its tolerance, shown where the
  // curve it was found on is stretched so much.
  const auto meetAt = [&](const gp_Pnt &p, double tolerance, double stretched) {
    const HuakLook seen = view->look(p);
    const gp_Pnt2d shown(seen.x, seen.y);
    const auto found = std::find_if(meetings.begin(), meetings.end(), [&](const Meeting &m) {
      return m.at.Distance(shown) <= m.within + tolerance * stretched + Precision::Confusion();
    });
    if (found == meetings.end())
      meetings.push_back({shown, tolerance * stretched});
    else
      found->within = std::max(found->within, tolerance * stretched + found->at.Distance(shown));
  };
  for (size_t k = 0; k < count; ++k) {
    const size_t curve = element(view->sources, tools[k], "image").curve;
    const auto &edge = view->curve(curve);
    const auto on = view->facesOf.find(curve);
    if (on == view->facesOf.end())
      continue;
    const double stretched = magnification(edge, view->projector);
    for (TopExp_Explorer v(edge, TopAbs_VERTEX); v.More(); v.Next())
      meetAt(BRep_Tool::Pnt(TopoDS::Vertex(v.Current())), BRep_Tool::Tolerance(TopoDS::Vertex(v.Current())), stretched);
  }
  return meetings;
}

// Parameter of `c3d` on [a, b] matching `point` for image `imageIndex` at `over`.
double edgeParameter(HuakView *view, size_t imageIndex, double over, double lineAlpha, const gp_Pnt &point,
                     const Handle(Geom_Curve) &c3d, double a, double b) {
  if (element(view->sources, imageIndex, "image").line)
    return std::clamp(a + (b - a) * lineAlpha, a, b);
  const double clamped = std::clamp(over, a, b);
  if (c3d->Value(clamped).Distance(point) <= Precision::Confusion())
    return clamped;
  GeomAPI_ProjectPointOnCurve onto(point, c3d, a, b);
  return onto.NbPoints() > 0 ? onto.LowerDistanceParameter() : clamped;
}

// Which side of `arcDir` a surface bends toward along the line of sight `rayUnit`,
// following OCCT's HLRBRep_EdgeFaceTool::CurvatureValue formula.
int curvatureSide(HuakView *view, const Handle(Geom_Surface) &surface, const gp_Pnt2d &uv,
                  const gp_Pnt &point, const gp_Vec &rayUnit, const gp_Dir2d &arcDir, double scale) {
  gp_Pnt sp;
  gp_Vec d1u, d1v, d2u, d2v, d2uv;
  surface->D2(uv.X(), uv.Y(), sp, d1u, d1v, d2u, d2v, d2uv);
  const double e = d1u.Dot(d1u), f = d1u.Dot(d1v), g = d1v.Dot(d1v);
  const double det = e * g - f * f;
  if (!(det > gp::Resolution()))
    return HUAK_SIDE_NONE;
  gp_Vec n = d1u.Crossed(d1v);
  if (!(n.Magnitude() > gp::Resolution()))
    return HUAK_SIDE_NONE;
  n.Normalize();
  const double du = d1u.Dot(rayUnit), dv = d1v.Dot(rayUnit);
  const double a = (g * du - f * dv) / det, b = (e * dv - f * du) / det;
  const double denom = e * a * a + 2 * f * a * b + g * b * b;
  if (!(denom > gp::Resolution()))
    return HUAK_SIDE_NONE;
  const double bend = (n.Dot(d2u) * a * a + 2 * n.Dot(d2uv) * a * b + n.Dot(d2v) * b * b) / denom;
  if (std::abs(bend) <= Precision::Angular())
    return HUAK_SIDE_NONE;
  gp_Pnt2d projected;
  gp_Vec2d dir2d;
  view->projector.Project(point, n * (bend > 0 ? 1.0 : -1.0), projected, dir2d);
  const double cross = arcDir.XY().Crossed(dir2d.XY());
  if (std::abs(cross) <= Precision::Angular() * scale)
    return HUAK_SIDE_NONE;
  return cross > 0 ? HUAK_SIDE_LEFT : HUAK_SIDE_RIGHT;
}

// Which side(s) of `arcDir` the local sheet of `onFace` occupies at `point`,
// and its oriented facing (+1 toward viewer, -1 away, 0 on fold or edge-on).
// Returns false only when a drawn `on_surface` curve lies outside the trimmed face.
bool faceSideAndFacing(HuakView *view, const TopoDS_Edge &edge, const Handle(Geom_Curve) &c3d,
                       double eParam, const HuakView::OnFace &onFace, const gp_Pnt &point,
                       const gp_Vec &rayUnit, const gp_Dir2d &arcDir, double scale,
                       int &side, int &facing) {
  side = HUAK_SIDE_NONE;
  facing = 0;
  const TopoDS_Face &face = faceOf(&view->model, onFace.source, onFace.face);
  const TopoDS_Face faceFwd = TopoDS::Face(face.Oriented(TopAbs_FORWARD));
  const Handle(Geom_Surface) surface = BRep_Tool::Surface(face);

  bool hasForward = false, hasReversed = false;
  for (TopExp_Explorer e(faceFwd, TopAbs_EDGE); e.More(); e.Next()) {
    if (!e.Current().IsSame(edge))
      continue;
    if (e.Current().Orientation() == TopAbs_FORWARD)
      hasForward = true;
    else if (e.Current().Orientation() == TopAbs_REVERSED)
      hasReversed = true;
  }
  const bool isBoundary = (hasForward != hasReversed);
  const TopAbs_Orientation edgeOri = hasForward ? TopAbs_FORWARD : TopAbs_REVERSED;

  gp_Pnt2d uv;
  double pf = 0, pl = 0;
  const Handle(Geom2d_Curve) pcurve = BRep_Tool::CurveOnSurface(
      isBoundary ? TopoDS::Edge(edge.Oriented(edgeOri)) : edge, faceFwd, pf, pl);
  if (!pcurve.IsNull()) {
    uv = pcurve->Value(std::clamp(eParam, pf, pl));
  } else {
    ShapeAnalysis_Surface analyzer(surface);
    double u0, u1, v0, v1;
    BRepTools::UVBounds(faceFwd, u0, u1, v0, v1);
    analyzer.SetDomain(u0, u1, v0, v1);
    uv = analyzer.ValueOfUV(point, Precision::Confusion());
  }
  {
    double u0, u1, v0, v1;
    BRepTools::UVBounds(faceFwd, u0, u1, v0, v1);
    if (surface->IsUPeriodic())
      uv.SetX(wrapPeriodic(uv.X(), u0, u1, surface->UPeriod()));
    if (surface->IsVPeriodic())
      uv.SetY(wrapPeriodic(uv.Y(), v0, v1, surface->VPeriod()));
  }
  if (onFace.drawn) {
    BRepTopAdaptor_FClass2d classifier(faceFwd, Precision::PConfusion());
    if (classifier.Perform(uv) == TopAbs_OUT)
      return false;
  }

  if (onFace.folds) {
    facing = 0;
    side = curvatureSide(view, surface, uv, point, rayUnit, arcDir, scale);
    return true;
  }

  gp_Dir nOri;
  if (!normalOf(surface, face, uv, nOri))
    return true;
  const double dot = gp_Vec(nOri).Dot(rayUnit);
  if (std::abs(dot) <= Precision::Angular()) {
    facing = 0;
    side = curvatureSide(view, surface, uv, point, rayUnit, arcDir, scale);
    return true;
  }
  facing = dot > 0 ? 1 : -1;

  if (!isBoundary) {
    side = HUAK_SIDE_BOTH;
    return true;
  }

  gp_Dir nGeom = nOri;
  if (face.Orientation() == TopAbs_REVERSED)
    nGeom.Reverse();
  gp_Pnt pc;
  gp_Vec tEdge;
  c3d->D1(eParam, pc, tEdge);
  if (edgeOri == TopAbs_REVERSED)
    tEdge.Reverse();
  gp_Vec tIn = gp_Vec(nGeom).Crossed(tEdge);
  if (!(tIn.Magnitude() > gp::Resolution()))
    return true;
  tIn.Normalize();
  gp_Pnt2d projected;
  gp_Vec2d dir2d;
  view->projector.Project(point, tIn, projected, dir2d);
  const double cross = arcDir.XY().Crossed(dir2d.XY());
  if (std::abs(cross) > Precision::Angular() * scale)
    side = cross > 0 ? HUAK_SIDE_LEFT : HUAK_SIDE_RIGHT;
  return true;
}

// Where an image that runs along an arc passes the arc's point at `at`: at
// the same parameter where the arc keeps the image's curve, otherwise where
// the part of the image along the arc stands nearest the point.
double onImage(HuakView *view, const HuakView::Arc &arc, const HuakView::Arc::Along &along, double at) {
  if (along.keeps)
    return at;
  const gp_Pnt2d p = arc.curve->Value(at);
  const auto &plane = view->plane(along.image);
  double best = plane->Value(along.first).Distance(p) <= plane->Value(along.last).Distance(p) ? along.first : along.last;
  Geom2dAPI_ProjectPointOnCurve onto(p, plane, along.first, along.last);
  if (onto.NbPoints() && onto.LowerDistance() < plane->Value(best).Distance(p))
    best = onto.LowerDistanceParameter();
  return best;
}
} // namespace

namespace huak::space::entry {
double leaving(const HuakView::Arc &arc, bool fromTail, const gp_Pnt2d &centre, double reach) {
  const size_t n = arc.points.size();
  const auto from = [&](size_t i) { return fromTail ? i : n - 1 - i; };
  size_t farthest = from(0);
  for (size_t i = 0; i < n; ++i) {
    const gp_Pnt2d &p = arc.points[from(i)];
    if (p.Distance(centre) < reach) {
      if (p.Distance(centre) > arc.points[farthest].Distance(centre))
        farthest = from(i);
      continue;
    }
    if (i == 0)
      return arc.at[from(i)];
    const std::function<double(double)> distance = [&](double t) {
      return arc.curve->Value(t).Distance(centre) - reach;
    };
    Scalar away(distance);
    const double a = arc.at[from(i - 1)], b = arc.at[from(i)];
    math_BracketedRoot root(away, std::min(a, b), std::max(a, b), Precision::PConfusion());
    if (!root.IsDone())
      throw std::runtime_error("cannot find where an arc leaves a vertex");
    return root.Root();
  }
  return arc.at[farthest];
}

int arrange(HuakView *view, const size_t *images, size_t count, const HuakCut *cuts,
            size_t cut_count, HuakArcs *out, char *error, size_t capacity) {
  return guarded(error, capacity, [&] {
    require(view, "view");
    requireArray(images, count, "images");
    requireArray(cuts, cut_count, "cuts");
    require(out, "out");
    std::map<size_t, size_t> toolOf;
    std::vector<TopoDS_Edge> edges;
    edges.reserve(count);
    for (size_t k = 0; k < count; ++k) {
      edges.push_back(view->image(images[k]));
      if (!toolOf.emplace(images[k], k).second)
        throw InvalidArgument("an image is arranged twice");
    }
    std::vector<Passage> apart;
    apart.reserve(cut_count);
    for (size_t k = 0; k < cut_count; ++k) {
      const auto found = toolOf.find(cuts[k].image);
      if (found == toolOf.end())
        throw InvalidArgument("a cut names an image that is not arranged");
      apart.push_back({found->second, cuts[k].parameter});
    }
    auto pieces = arrangeImages(edges, meetingsOf(view, images, count), apart);
    view->arcs.clear();
    view->arcs.reserve(pieces.size());
    auto &items = view->result(view->arcItems);
    items.reserve(pieces.size());
    auto &rows = view->result(view->arcOrigins);
    rows.reserve(pieces.size());
    size_t vertexCount = 0;
    for (auto &piece : pieces) {
      HuakView::Arc arc;
      arc.edge = std::move(piece.edge);
      BRep_Tool::Range(arc.edge, arc.first, arc.last);
      arc.curve = new Geom2dAdaptor_Curve(piece.plane);
      arc.at = std::move(piece.at);
      arc.points = std::move(piece.points);
      arc.offs = std::move(piece.offs);
      arc.blur = BRep_Tool::Tolerance(arc.edge);
      TopoDS_Vertex tail, head;
      TopExp::Vertices(arc.edge, tail, head);
      {
        const gp_Pnt from = BRep_Tool::Pnt(tail), to = BRep_Tool::Pnt(head);
        arc.tail = gp_Pnt2d(from.X(), from.Y());
        arc.head = gp_Pnt2d(to.X(), to.Y());
        arc.tailReach = BRep_Tool::Tolerance(tail);
        arc.headReach = BRep_Tool::Tolerance(head);
        arc.tailLeaves = leaving(arc, true, arc.tail, arc.tailReach);
        arc.headLeaves = leaving(arc, false, arc.head, arc.headReach);
      }
      {
        double from = arc.first, to = arc.last;
        BRepLib::FindValidRange(arc.edge, from, to);
        arc.middle = (from + to) / 2;
      }
      // The box about its polyline, as far as it may stand from it.
      for (const auto &p : arc.points)
        arc.box.Add(p.XY());
      arc.box.Enlarge(*std::max_element(arc.offs.begin(), arc.offs.end()) + arc.blur + Precision::Confusion());
      // The arc keeps the curve of the image it is a piece of, over that
      // piece: another piece of that image may run back along it.
      for (const auto &part : piece.parts) {
        double f, l;
        const bool keeps = BRep_Tool::Curve(arc.edge, f, l) == BRep_Tool::Curve(edges[part.tool], f, l) &&
                           std::abs(part.first - arc.first) <= Precision::PConfusion() &&
                           std::abs(part.last - arc.last) <= Precision::PConfusion();
        arc.along.push_back({images[part.tool], part.first, part.last, part.first_vertex, part.last_vertex, keeps, 0});
        arc.along.back().middle = onImage(view, arc, arc.along.back(), arc.middle);
        vertexCount = std::max(vertexCount, std::max(part.first_vertex, part.last_vertex) + 1);
      }
      gp_Pnt2d at;
      gp_Vec2d tangent;
      arc.curve->D1(arc.middle, at, tangent);
      if (!(tangent.Magnitude() > gp::Resolution()))
        throw std::runtime_error("an arc stands still at its middle");
      const gp_Dir2d arcDir(tangent);
      const size_t first = rows.size();
      for (const auto &along : arc.along) {
        const double over = along.middle;
        double firstLeaves = arc.tailLeaves, lastLeaves = arc.headLeaves;
        if (!along.keeps) {
          const gp_Pnt2d pFirst = view->plane(along.image)->Value(along.first);
          const bool reversed = pFirst.Distance(arc.head) < pFirst.Distance(arc.tail);
          firstLeaves = onImage(view, arc, along, reversed ? arc.headLeaves : arc.tailLeaves);
          lastLeaves = onImage(view, arc, along, reversed ? arc.tailLeaves : arc.headLeaves);
        }
        const auto sample = view->sampleAlong(along.image, along.first, over, along.last, firstLeaves, lastLeaves);
        const gp_Pnt &point = sample.point;
        const HuakLook &seen = sample.seen;
        HuakArcOrigin origin{along.image,
                             along.first,
                             along.last,
                             seen.x,
                             seen.y,
                             seen.depth,
                             sample.first_depth,
                             sample.last_depth,
                             view->curveTolerance(along.image),
                             sample.first_tol,
                             sample.last_tol,
                             along.first_vertex,
                             along.last_vertex,
                             {HUAK_NO_FACE, HUAK_NO_FACE},
                             {HUAK_NO_FACE, HUAK_NO_FACE},
                             {HUAK_SIDE_NONE, HUAK_SIDE_NONE},
                             {0, 0}};
        const size_t curveIndex = element(view->sources, along.image, "image").curve;
        const auto on = view->facesOf.find(curveIndex);
        if (on != view->facesOf.end() && !on->second.empty()) {
          if (on->second.size() > 2)
            throw std::runtime_error("a curve lies on more than two faces");
          const TopoDS_Edge &edge = view->curve(curveIndex);
          double a = 0, b = 0;
          const Handle(Geom_Curve) c3d = BRep_Tool::Curve(edge, a, b);
          gp_Vec ray = view->toward(point);
          if (!c3d.IsNull() && ray.Magnitude() > gp::Resolution()) {
            ray.Normalize();
            const double eParam = edgeParameter(view, along.image, over, sample.line_alpha, point, c3d, a, b);
            const double scale =
                view->projector.Perspective()
                    ? 1.0 / std::max(gp::Resolution(), 1.0 - seen.depth / view->projector.Focus())
                    : 1.0;
            size_t slot = 0;
            for (const auto &onFace : on->second) {
              int side = HUAK_SIDE_NONE, facing = 0;
              if (!faceSideAndFacing(view, edge, c3d, eParam, onFace, point, ray, arcDir, scale, side, facing))
                continue;
              origin.source[slot] = onFace.source;
              origin.face[slot] = onFace.face;
              origin.side[slot] = side;
              origin.facing[slot] = facing;
              ++slot;
            }
          }
        }
        rows.push_back(origin);
      }
      items.push_back({first, rows.size() - first});
      view->arcs.push_back(std::move(arc));
    }
    *out = {items.data(), rows.data(), items.size(), vertexCount};
  });
}
} // namespace huak::space::entry
