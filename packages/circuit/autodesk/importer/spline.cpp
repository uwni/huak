// OCCT bindings for DXF curves.
#include <Geom2dConvert_BSplineCurveToBezierCurve.hxx>
#include <Geom2d_BSplineCurve.hxx>
#include <Geom2d_BezierCurve.hxx>
#include <Precision.hxx>
#include <IntAna2d_AnaIntersection.hxx>
#include <gp_Circ2d.hxx>
#include <gp_Lin2d.hxx>

extern "C" double circuit_confusion() noexcept { return Precision::Confusion(); }

extern "C" int circuit_line_circle(const double *a, const double *b, const double *center,
                                    double radius, double *out) noexcept {
    try {
        const gp_Lin2d line(gp_Pnt2d(a[0], a[1]), gp_Dir2d(b[0] - a[0], b[1] - a[1]));
        const gp_Circ2d circle(gp_Ax2d(gp_Pnt2d(center[0], center[1]), gp_Dir2d(1, 0)), radius);
        const IntAna2d_AnaIntersection hits(line, circle);
        if (!hits.IsDone()) return -1;
        for (int i = 1; i <= hits.NbPoints(); ++i) {
            const auto &point = hits.Point(i).Value();
            *out++ = point.X();
            *out++ = point.Y();
        }
        return hits.NbPoints();
    } catch (...) {
        return -1;
    }
}

extern "C" bool circuit_cubic_arcs(const double *xy, int count, const double *knots,
                                   const int *multiplicities, int distinct, double *out) noexcept {
    try {
        NCollection_Array1<gp_Pnt2d> points(1, count);
        NCollection_Array1<double> values(1, distinct);
        NCollection_Array1<int> mults(1, distinct);
        for (int i = 0; i < count; ++i)
            points(i + 1) = gp_Pnt2d(xy[2 * i], xy[2 * i + 1]);
        for (int i = 0; i < distinct; ++i) {
            values(i + 1) = knots[i];
            mults(i + 1) = multiplicities[i];
        }
        occ::handle<Geom2d_BSplineCurve> curve = new Geom2d_BSplineCurve(points, values, mults, 3);
        Geom2dConvert_BSplineCurveToBezierCurve split(curve);
        if (split.NbArcs() != distinct - 1) return false;
        for (int i = 1; i <= split.NbArcs(); ++i) {
            const auto arc = split.Arc(i);
            if (arc->NbPoles() != 4) return false;
            for (int j = 1; j <= 4; ++j) {
                *out++ = arc->Pole(j).X();
                *out++ = arc->Pole(j).Y();
            }
        }
        return true;
    } catch (...) {
        return false;
    }
}
