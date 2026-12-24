// The two exact projected curves have a shared endpoint and a crossing a few
// millionths away, which OCCT's own curve intersector does not tell from
// it. The arrangement keeps both: two vertices at which arcs of both curves
// end, so that the small region between them stays bounded; losing one of
// these incidences used to leave a region's boundary crossing itself.
#include "../src/drawing/space/projection.h"
#include "../src/drawing/space/space.hxx"
#include <BRepBuilderAPI_MakeEdge.hxx>
#include <algorithm>
#include <Geom_BSplineCurve.hxx>
#include <NCollection_Array1.hxx>
#include <TopExp.hxx>
#include <cstddef>
#include <cstdio>

namespace {
int boundaryContract() {
  const auto *api = huak_space_api_v8();
  if (!api) return 1;
  // The table matches this header's version and size, with every entry.
  if (api->abi_version != HUAK_SPACE_ABI_VERSION || api->size != sizeof(*api))
    return 1;
  const char *entries = reinterpret_cast<const char *>(&api->build);
  for (size_t at = 0; at + sizeof(void *) <= sizeof(*api) - offsetof(HuakProjectionV8, build);
       at += sizeof(void *))
    if (!*reinterpret_cast<void *const *>(entries + at)) return 1;

  HuakModelShape segment{};
  segment.kind = HUAK_SEGMENT;
  segment.args[3] = 10;
  const size_t root = 0;
  HuakModel *model = nullptr;
  char error[256]{};
  if (api->build(&segment, 1, &root, 1, 0.01, &model, error, sizeof(error)) != HUAK_SPACE_OK) {
    std::fprintf(stderr, "%s\n", error);
    return 1;
  }
  HuakShape info{};
  HuakView *view = nullptr;
  HuakFrame frame{};
  HuakIndices curves{};
  ptrdiff_t image = -1;
  HuakPaths paths{};
  const double eye[3] = {0, 0, 1}, x[3] = {1, 0, 0};
  bool valid = api->shape(model, 0, &info, error, sizeof(error)) == HUAK_SPACE_OK &&
               info.faces == 0 && !info.empty &&
               api->view(model, eye, x, 0, &view, &frame, error, sizeof(error)) == HUAK_SPACE_OK &&
               api->curves(view, 0, &curves, error, sizeof(error)) == HUAK_SPACE_OK &&
               curves.count == 1 &&
               api->project(view, curves.items, 1, 0, 0.01, &image, error, sizeof(error)) == HUAK_SPACE_OK &&
               image >= 0;
  if (valid) {
    const HuakPiece piece{static_cast<size_t>(image), 1, 0, 0};
    valid = api->approximate(view, &piece, 1, 0.01, &paths, error, sizeof(error)) == HUAK_SPACE_OK &&
            paths.count == 1 && paths.offsets[1] == 2 &&
            paths.commands[0].op == HUAK_MOVE && paths.commands[1].op == HUAK_LINE;
  }
  // The boundary rejects null pointers and indices that name nothing, with or
  // without room for a message.
  HuakFace face{};
  const size_t missing = 7;
  const bool rejected =
      api->face(model, 0, 0, &face, error, sizeof(error)) == HUAK_SPACE_OUT_OF_RANGE &&
      api->shape(model, 1, &info, nullptr, 0) == HUAK_SPACE_OUT_OF_RANGE &&
      api->shape(model, 0, nullptr, error, sizeof(error)) == HUAK_SPACE_INVALID_ARGUMENT &&
      api->curves(nullptr, 0, &curves, error, sizeof(error)) == HUAK_SPACE_INVALID_ARGUMENT &&
      api->project(view, nullptr, 1, 0, 0.01, &image, error, sizeof(error)) == HUAK_SPACE_INVALID_ARGUMENT &&
      api->project(view, &missing, 1, 0, 0.01, &image, error, sizeof(error)) == HUAK_SPACE_OUT_OF_RANGE;
  if (!rejected) std::fprintf(stderr, "argument checks failed: %s\n", error);
  // Releasing null does nothing.
  api->release_view(nullptr);
  api->release_model(nullptr);
  if (view) api->release_view(view);
  api->release_model(model);
  return valid && rejected ? 0 : 1;
}

int arrangeCloseCrossing() {
  const gp_Pnt first[] = {
      {-22.51423950163073, 3.6745742715379239, 0},
      {-22.481283512812013, 3.6200111662832239, 0},
      {-22.458860727876246, 3.5768462583609968, 0},
      {-22.44529107047779, 3.5454264079015503, 0},
      {-22.438484925666806, 3.5256858330061638, 0},
      {-22.435876534026978, 3.5169768460387383, 0},
      {-22.434343744096331, 3.5178471139480347, 0}};
  const gp_Pnt second[] = {
      {-22.434343744096331, 3.5178471139480347, 0},
      {-22.433981388967055, 3.5158969837119689, 0},
      {-22.480876146613571, 3.6613754528657254, 0},
      {-22.439441206355486, 3.8154524433091592, 0},
      {-22.434757415199201, 3.8296978566705318, 0}};
  auto edge = [](const auto &points, double start) {
    const int n = sizeof(points) / sizeof(points[0]);
    NCollection_Array1<gp_Pnt> poles(1, n);
    for (int i = 0; i < n; ++i)
      poles(i + 1) = points[i];
    NCollection_Array1<double> knots(1, 2);
    knots(1) = start;
    knots(2) = 1;
    NCollection_Array1<int> multiplicities(1, 2);
    multiplicities.Init(n);
    return BRepBuilderAPI_MakeEdge(
               new Geom_BSplineCurve(poles, knots, multiplicities, n - 1))
        .Edge();
  };
  const std::vector<TopoDS_Edge> images{edge(first, 0.95120232690684425), edge(second, 0)};
  const auto arcs = huak::space::arrangeImages(images, {}, {});
  // The vertices at which arcs of both curves end: the shared end, and the
  // crossing beside it that bounds the small region between them.
  std::vector<std::pair<TopoDS_Vertex, int>> ends;
  for (const auto &arc : arcs) {
    int of = 0;
    for (const auto &part : arc.parts)
      of |= 1 << part.tool;
    TopoDS_Vertex a, b;
    TopExp::Vertices(arc.edge, a, b);
    for (const auto &vertex : {a, b}) {
      const auto known = std::find_if(ends.begin(), ends.end(), [&](const auto &end) { return end.first.IsSame(vertex); });
      if (known == ends.end())
        ends.push_back({vertex, of});
      else
        known->second |= of;
    }
  }
  const auto shared = std::count_if(ends.begin(), ends.end(), [](const auto &end) { return end.second == 3; });
  if (shared != 2) {
    std::fprintf(stderr, "arcs of both curves end at %td vertices, expected the shared end and the crossing\n", shared);
    return 1;
  }
  return 0;
}

int nearestAlongCollinearNoise() {
  // Two collinear segments tilted by ~cos(90deg) = 6.12323e-17, where
  // ab.Crossed(cd) can leave a non-zero rounding residual on non-FMA targets.
  const gp_Pnt2d a(6.123233995736766e-16, 10.0), b(0.0, 0.0);
  const gp_Pnt2d c(1.2246467991473532e-16, 2.0), d(4.898587196589413e-16, 8.0);
  const auto [s, r] = huak::space::nearestAlong(a, b, c, d);
  const gp_Pnt2d p = a.Translated(gp_Vec2d(a, b) * s);
  const gp_Pnt2d q = c.Translated(gp_Vec2d(c, d) * r);
  if (p.Distance(q) > 1e-12) {
    std::fprintf(stderr, "nearestAlong collinear noise: distance=%g s=%g r=%g\n", p.Distance(q), s, r);
    return 1;
  }
  return 0;
}
} // namespace

int main() { return boundaryContract() + arrangeCloseCrossing() + nearestAlongCollinearNoise() == 0 ? 0 : 1; }
