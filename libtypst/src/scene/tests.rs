use super::*;
use crate::layout::Options;

#[test]
fn pdf_import_uses_native_decoding_and_owns_its_page() {
    let context =
        crate::context::Context::new(vec![], vec![], vec![], Default::default(), TYPST_CONTEXT_NO_BUILTIN_FONTS)
            .unwrap();
    let frame = Frame::hard(Size::new(Abs::pt(50.0), Abs::pt(30.0)));
    let bytes = crate::export::pdf(&crate::export::from_frame(&frame), "", "").unwrap();
    assert!(Scene::from_pdf(&context, b"not a PDF", 0).is_err());
    assert!(Scene::from_pdf(&context, &bytes, 1).is_err());
    assert!(Scene::from_pdf(&context, &bytes, usize::MAX).is_err());
    let (scene, _) = Scene::from_pdf(&context, &bytes, 0).unwrap();
    assert_eq!(scene.frame.size(), frame.size());
    drop(bytes);
    drop(context);
    let document = crate::export::from_frame(&scene.frame);
    assert!(crate::export::pdf(&document, "", "")
        .unwrap()
        .starts_with(b"%PDF-"));
    // Upstream explicitly rejects imported PDF pages for these standards.
    assert!(crate::export::pdf(&document, "a-2b", "").is_err());
}

fn line() -> Vec<TypstPathSegment> {
    vec![
        TypstPathSegment {
            kind: TYPST_SEGMENT_MOVE,
            p1: TypstPoint { x: 2.0, y: 3.0 },
            ..Default::default()
        },
        TypstPathSegment {
            kind: TYPST_SEGMENT_LINE,
            p1: TypstPoint { x: 20.0, y: 13.0 },
            ..Default::default()
        },
    ]
}

#[test]
fn native_scene_preserves_nested_content_transform_clip_and_stroke() {
    let child = Arc::new(
        Scene::new(
            50.0,
            30.0,
            [Ok(SceneCommand {
                content: SceneContent::Path {
                    segments: &line(),
                    style: PathStyle {
                        fill: None,
                        fill_gradient: None,
                        stroke_gradient: None,
                        fill_rule: TYPST_FILL_EVENODD,
                        stroke: Some(StrokeStyle {
                            color: TypstColor {
                                r: 0.1,
                                g: 0.2,
                                b: 0.3,
                                a: 0.8,
                            },
                            width_pt: 2.5,
                            line_cap: TYPST_CAP_ROUND,
                            line_join: TYPST_JOIN_BEVEL,
                            miter_limit: 7.0,
                            dashes: &[3.0, 1.0],
                            dash_phase_pt: 0.5,
                        }),
                    },
                },
                transform: TypstTransform::default(),
                clip: None,
                tag: None,
                isolate_transform: false,
            })],
        )
        .unwrap(),
    );
    let weak = Arc::downgrade(&child);
    let parent = Scene::new(
        80.0,
        50.0,
        [Ok(SceneCommand {
            content: SceneContent::Frame(&child.frame),
            transform: TypstTransform {
                xx: 2.0,
                dy: 11.0,
                ..Default::default()
            },
            clip: Some(&line()),
            tag: Some("stable-scene-item"),
            isolate_transform: true,
        })],
    )
    .unwrap();
    drop(child);
    assert!(weak.upgrade().is_none());
    let (_, FrameItem::Group(group)) = parent.frame.items().next().unwrap() else {
        panic!("expected native group")
    };
    assert_eq!(group.transform.sx.get(), 2.0);
    assert_eq!(group.transform.ty.to_pt(), 11.0);
    assert!(group.clip.is_some());
    assert!(group.frame.kind().is_hard());
    assert_eq!(group.label.unwrap().resolve().as_str(), "stable-scene-item");
}

#[test]
fn native_frame_owns_text_after_layout_scene_and_context_owners_drop() {
    let context = crate::context::Context::new(vec![], vec![], vec![], Default::default(), 0).unwrap();
    let (layout, _) = context
        .layout("Owned café $x^2$", "ownership.typ", Options::default(), 0)
        .unwrap();
    let layout = Arc::new(layout);
    let weak_layout = Arc::downgrade(&layout);
    let child = Arc::new(
        Scene::new(
            150.0,
            60.0,
            [Ok(SceneCommand {
                content: SceneContent::Frame(&layout.frame),
                transform: TypstTransform::default(),
                clip: None,
                tag: None,
                isolate_transform: false,
            })],
        )
        .unwrap(),
    );
    drop(layout);
    assert!(weak_layout.upgrade().is_none());
    let weak_scene = Arc::downgrade(&child);
    let parent = Scene::new(
        180.0,
        80.0,
        [Ok(SceneCommand {
            content: SceneContent::Frame(&child.frame),
            transform: TypstTransform::default(),
            clip: None,
            tag: None,
            isolate_transform: false,
        })],
    )
    .unwrap();
    drop(child);
    assert!(weak_scene.upgrade().is_none());
    drop(context);

    let document = crate::export::from_frame(&parent.frame);
    let svg = crate::export::svg(&document, 0).unwrap();
    assert!(svg.starts_with(b"<svg"));
    assert!(svg.windows(b"<use".len()).any(|part| part == b"<use"));
    let pdf = crate::export::pdf(&document, "", "").unwrap();
    assert!(pdf.starts_with(b"%PDF-"));
    assert!(pdf
        .windows(b"/ToUnicode".len())
        .any(|part| part == b"/ToUnicode"));
}

#[test]
fn invalid_curve_and_style_fail_before_native_rendering() {
    assert!(curve(&line()[1..]).is_err());
    let mut path = line();
    path[0].p1.x = f64::NAN;
    assert!(curve(&path).is_err());
    assert!(Scene::new(f64::INFINITY, 30.0, std::iter::empty()).is_err());
}

fn rect_segments(x: f64, y: f64, w: f64, h: f64) -> Vec<TypstPathSegment> {
    vec![
        TypstPathSegment {
            kind: TYPST_SEGMENT_MOVE,
            p1: TypstPoint { x, y },
            ..Default::default()
        },
        TypstPathSegment {
            kind: TYPST_SEGMENT_LINE,
            p1: TypstPoint { x: x + w, y },
            ..Default::default()
        },
        TypstPathSegment {
            kind: TYPST_SEGMENT_LINE,
            p1: TypstPoint { x: x + w, y: y + h },
            ..Default::default()
        },
        TypstPathSegment {
            kind: TYPST_SEGMENT_LINE,
            p1: TypstPoint { x, y: y + h },
            ..Default::default()
        },
        TypstPathSegment {
            kind: TYPST_SEGMENT_CLOSE,
            ..Default::default()
        },
    ]
}

fn linear_grad(x0: f64, y0: f64, x1: f64, y1: f64) -> (Paint, GradientFrame) {
    let colors = [
        TypstColor { r: 0.9, g: 0.1, b: 0.2, a: 1.0 },
        TypstColor { r: 0.1, g: 0.3, b: 0.9, a: 1.0 },
    ];
    gradient(
        &TypstGradient {
            kind: TYPST_GRADIENT_LINEAR,
            flags: 0,
            start: TypstPoint { x: x0, y: y0 },
            end: TypstPoint { x: x1, y: y1 },
            colors: colors.as_ptr(),
            count: colors.len(),
            offsets: std::ptr::null(),
        },
        &colors,
        None,
    )
    .unwrap()
}

fn radial_grad(cx: f64, cy: f64, r: f64) -> (Paint, GradientFrame) {
    let colors = [
        TypstColor { r: 1.0, g: 0.8, b: 0.0, a: 1.0 },
        TypstColor { r: 0.0, g: 0.5, b: 0.4, a: 1.0 },
    ];
    gradient(
        &TypstGradient {
            kind: TYPST_GRADIENT_RADIAL,
            flags: 0,
            start: TypstPoint { x: cx, y: cy },
            end: TypstPoint { x: cx + r, y: cy },
            colors: colors.as_ptr(),
            count: colors.len(),
            offsets: std::ptr::null(),
        },
        &colors,
        None,
    )
    .unwrap()
}

fn export_svg_pdf(scene: &Scene) -> (Vec<u8>, Vec<u8>) {
    let doc = crate::export::from_frame(&scene.frame);
    (
        crate::export::svg(&doc, 0).unwrap(),
        crate::export::pdf(&doc, "", "").unwrap(),
    )
}

#[test]
fn pure_translation_places_solid_curves_without_group_wrappers() {
    let dx = 17.5;
    let dy = 9.25;
    let local = rect_segments(2.0, 3.0, 20.0, 12.0);
    let solid_fill = Some(TypstColor { r: 0.2, g: 0.5, b: 0.7, a: 0.9 });
    let make_stroke = || {
        Some(StrokeStyle {
            color: TypstColor { r: 0.1, g: 0.1, b: 0.1, a: 1.0 },
            width_pt: 1.5,
            line_cap: TYPST_CAP_ROUND,
            line_join: TYPST_JOIN_MITER,
            miter_limit: 4.0,
            dashes: &[4.0, 2.0],
            dash_phase_pt: 1.0,
        })
    };
    let mut legacy_child = Frame::soft(Size::new(Abs::pt(100.0), Abs::pt(60.0)));
    PathStyle {
        fill: solid_fill,
        fill_gradient: None,
        stroke_gradient: None,
        fill_rule: TYPST_FILL_NONZERO,
        stroke: make_stroke(),
    }
    .push_into(&local, &mut legacy_child, Point::zero())
    .unwrap();
    let mut legacy_group = GroupItem::new(legacy_child);
    legacy_group.transform = Transform::translate(Abs::pt(dx), Abs::pt(dy));
    let mut legacy_frame = Frame::hard(Size::new(Abs::pt(100.0), Abs::pt(60.0)));
    legacy_frame.push(Point::zero(), FrameItem::Group(legacy_group));

    let translated = Scene::new(
        100.0,
        60.0,
        [Ok(SceneCommand {
            content: SceneContent::Path {
                segments: &local,
                style: PathStyle {
                    fill: solid_fill,
                    fill_gradient: None,
                    stroke_gradient: None,
                    fill_rule: TYPST_FILL_NONZERO,
                    stroke: make_stroke(),
                },
            },
            transform: TypstTransform { dx, dy, ..Default::default() },
            clip: None,
            tag: None,
            isolate_transform: false,
        })],
    )
    .unwrap();
    assert_eq!(translated.frame.items().count(), 1);
    let (pos, item) = translated.frame.items().next().unwrap();
    assert_eq!(*pos, Point::new(Abs::pt(dx), Abs::pt(dy)));
    assert!(matches!(item, FrameItem::Shape(_, _)));
    let (svg_t, pdf_t) = export_svg_pdf(&translated);
    let (svg_l, pdf_l) = export_svg_pdf(&Scene { frame: legacy_frame });
    assert_eq!(svg_t, svg_l);
    assert_eq!(pdf_t, pdf_l);
}

#[test]
fn pure_translation_matches_pretranslated_gradients_for_fill_stroke_mixed_and_dual() {
    let dx = 14.0;
    let dy = 8.0;
    let local = rect_segments(4.0, 5.0, 20.0, 10.0);
    let shifted = rect_segments(4.0 + dx, 5.0 + dy, 20.0, 10.0);
    let solid = Some(TypstColor { r: 0.3, g: 0.4, b: 0.5, a: 1.0 });
    let mk_stroke = || {
        Some(StrokeStyle {
            color: TypstColor { r: 0.8, g: 0.2, b: 0.1, a: 1.0 },
            width_pt: 2.0,
            line_cap: TYPST_CAP_BUTT,
            line_join: TYPST_JOIN_MITER,
            miter_limit: 4.0,
            dashes: &[],
            dash_phase_pt: 0.0,
        })
    };

    // Compare translated scene against the legacy outer soft-group path (exact
    // SVG/PDF byte equality) and against explicit pre-translated curves/gradients.
    let build = |which: usize, shift: f64| -> (&'static str, Option<(Paint, GradientFrame)>, Option<(Paint, GradientFrame)>, bool, bool, usize) {
        let (sx, sy) = (dx * shift, dy * shift);
        match which {
            0 => ("fill-linear", Some(linear_grad(4.0 + sx, 5.0 + sy, 24.0 + sx, 15.0 + sy)), None, true, false, 1),
            1 => ("fill-radial+solid-stroke", Some(radial_grad(14.0 + sx, 10.0 + sy, 8.0)), None, true, true, 1),
            2 => ("solid-fill+stroke-linear", None, Some(linear_grad(4.0 + sx, 5.0 + sy, 24.0 + sx, 5.0 + sy)), true, true, 1),
            3 => ("stroke-radial-only", None, Some(radial_grad(14.0 + sx, 10.0 + sy, 9.0)), false, true, 1),
            4 => ("dual-same-bounds", Some(linear_grad(4.0 + sx, 5.0 + sy, 24.0 + sx, 15.0 + sy)), Some(linear_grad(4.0 + sx, 5.0 + sy, 24.0 + sx, 15.0 + sy)), true, true, 1),
            5 => ("dual-distinct-bounds", Some(linear_grad(4.0 + sx, 5.0 + sy, 24.0 + sx, 15.0 + sy)), Some(radial_grad(14.0 + sx, 10.0 + sy, 9.0)), true, true, 2),
            _ => unreachable!(),
        }
    };

    for which in 0..6 {
        let (name, lfg, lsg, has_fill, has_stroke, expected_items) = build(which, 0.0);
        let (_, fg, sg, _, _, _) = build(which, 0.0);
        let (_, sfg, ssg, _, _, _) = build(which, 1.0);
        let mut legacy_child = Frame::soft(Size::new(Abs::pt(120.0), Abs::pt(80.0)));
        PathStyle {
            fill: has_fill.then_some(solid.unwrap()),
            fill_gradient: lfg,
            stroke_gradient: lsg,
            fill_rule: TYPST_FILL_NONZERO,
            stroke: if has_stroke { mk_stroke() } else { None },
        }
        .push_into(&local, &mut legacy_child, Point::zero())
        .unwrap();
        let mut legacy_group = GroupItem::new(legacy_child);
        legacy_group.transform = Transform::translate(Abs::pt(dx), Abs::pt(dy));
        let mut legacy_frame = Frame::hard(Size::new(Abs::pt(120.0), Abs::pt(80.0)));
        legacy_frame.push(Point::zero(), FrameItem::Group(legacy_group));
        let (svg_legacy, pdf_legacy) = export_svg_pdf(&Scene { frame: legacy_frame });

        let translated = Scene::new(
            120.0,
            80.0,
            [Ok(SceneCommand {
                content: SceneContent::Path {
                    segments: &local,
                    style: PathStyle {
                        fill: has_fill.then_some(solid.unwrap()),
                        fill_gradient: fg,
                        stroke_gradient: sg,
                        fill_rule: TYPST_FILL_NONZERO,
                        stroke: if has_stroke { mk_stroke() } else { None },
                    },
                },
                transform: TypstTransform { dx, dy, ..Default::default() },
                clip: None,
                tag: None,
                isolate_transform: false,
            })],
        )
        .unwrap();
        assert_eq!(translated.frame.items().count(), expected_items, "{name}");
        // Every pushed item is directly a hard gradient frame (no outer soft wrapper).
        for (pos, item) in translated.frame.items() {
            let FrameItem::Group(group) = item else {
                panic!("{name}: expected direct gradient frame");
            };
            assert!(group.frame.kind().is_hard(), "{name}");
            assert!(group.transform.is_identity(), "{name}");
            assert_ne!(*pos, Point::zero(), "{name}");
        }

        let (svg_t, pdf_t) = export_svg_pdf(&translated);
        assert_eq!(svg_t, svg_legacy, "{name} SVG must match legacy translated group byte-for-byte");
        assert_eq!(pdf_t, pdf_legacy, "{name} PDF must match legacy translated group byte-for-byte");

        let pretranslated = Scene::new(
            120.0,
            80.0,
            [Ok(SceneCommand {
                content: SceneContent::Path {
                    segments: &shifted,
                    style: PathStyle {
                        fill: has_fill.then_some(solid.unwrap()),
                        fill_gradient: sfg,
                        stroke_gradient: ssg,
                        fill_rule: TYPST_FILL_NONZERO,
                        stroke: if has_stroke { mk_stroke() } else { None },
                    },
                },
                transform: TypstTransform::default(),
                clip: None,
                tag: None,
                isolate_transform: false,
            })],
        )
        .unwrap();

        let (svg_p, pdf_p) = export_svg_pdf(&pretranslated);
        assert!(svg_p.starts_with(b"<svg"), "{name}");
        assert!(pdf_p.starts_with(b"%PDF-"), "{name}");
        for ((pos_t, item_t), (pos_p, item_p)) in
            translated.frame.items().zip(pretranslated.frame.items())
        {
            assert!((pos_t.x.to_pt() - pos_p.x.to_pt()).abs() < 1e-9, "{name}");
            assert!((pos_t.y.to_pt() - pos_p.y.to_pt()).abs() < 1e-9, "{name}");
            let (FrameItem::Group(gt), FrameItem::Group(gp)) = (item_t, item_p) else {
                unreachable!()
            };
            assert_eq!(gt.frame.size(), gp.frame.size(), "{name}");
            // Verify shape world-space point matches pretranslated curve point.
            let (spos_t, FrameItem::Shape(st, _)) = gt.frame.items().next().unwrap() else {
                unreachable!()
            };
            let (spos_p, FrameItem::Shape(sp, _)) = gp.frame.items().next().unwrap() else {
                unreachable!()
            };
            let (Geometry::Curve(ct), Geometry::Curve(cp)) = (&st.geometry, &sp.geometry) else {
                unreachable!()
            };
            let (CurveItem::Move(mt), CurveItem::Move(mp)) = (&ct.0[0], &cp.0[0]) else {
                unreachable!()
            };
            let world_t = *pos_t + *spos_t + *mt;
            let world_p = *pos_p + *spos_p + *mp;
            assert!((world_t.x.to_pt() - world_p.x.to_pt()).abs() < 1e-9, "{name}");
            assert!((world_t.y.to_pt() - world_p.y.to_pt()).abs() < 1e-9, "{name}");
        }
    }
}

#[test]
fn clip_tag_isolated_and_non_translation_transforms_keep_group_frames() {
    let segs = rect_segments(0.0, 0.0, 10.0, 10.0);
    let fill = Some(TypstColor { r: 0.0, g: 0.0, b: 0.0, a: 1.0 });
    let make = |transform: TypstTransform, clip: bool, tag: Option<&str>, isolate: bool| {
        Scene::new(
            60.0,
            60.0,
            [Ok(SceneCommand {
                content: SceneContent::Path {
                    segments: &segs,
                    style: PathStyle { fill, ..Default::default() },
                },
                transform,
                clip: clip.then_some(segs.as_slice()),
                tag,
                isolate_transform: isolate,
            })],
        )
        .unwrap()
    };

    let pure = TypstTransform { dx: 5.0, dy: 6.0, ..Default::default() };
    for (name, scene) in [
        ("clip", make(pure, true, None, false)),
        ("tag", make(pure, false, Some("animated"), false)),
        ("isolate", make(pure, false, None, true)),
        ("scale", make(TypstTransform { xx: 2.0, dx: 5.0, ..Default::default() }, false, None, false)),
        ("reflect", make(TypstTransform { xx: -1.0, dx: 5.0, ..Default::default() }, false, None, false)),
        ("rotate", make(TypstTransform { xx: 0.0, yx: 1.0, xy: -1.0, yy: 0.0, dx: 5.0, dy: 6.0 }, false, None, false)),
        ("shear", make(TypstTransform { xy: 0.5, dx: 5.0, ..Default::default() }, false, None, false)),
    ] {
        let (_, item) = scene.frame.items().next().unwrap();
        assert!(matches!(item, FrameItem::Group(_)), "{name} must keep group frame");
    }
}
