//! The text metrics probe: a `context` element that stands where a request's
//! content goes. Typst resolves the styles active at a place only while it
//! lays content out, and calls a context element's function with them. The
//! probe's function reads the metrics of the style's font and returns them in
//! a metadata element; the query reads that element back from the laid-out
//! frame's introspection tags. Nothing in the frame is measured.
use std::sync::LazyLock;

use comemo::Tracked;
use typst_core::diag::{bail, At, SourceResult};
use typst_core::engine::Engine;
use typst_core::foundations::{
    Args, CastInfo, Content, Context, ContextElem, Func, NativeElement, NativeFuncData,
    NativeFuncPtr, Scope, Value,
};
use typst_core::introspection::{MetadataElem, Tag};
use typst_core::layout::{Frame, FrameItem};
use typst_core::text::{families, variant, TextElem};
use typst_core::World;

use crate::abi::TypstTextMetrics;

static PROBE: NativeFuncData = NativeFuncData {
    function: NativeFuncPtr(&metrics),
    name: "text-metrics",
    title: "Text Metrics",
    docs: "The metrics of the active text style's font.",
    def_site: None,
    keywords: &[],
    contextual: true,
    scope: LazyLock::new(&Scope::new),
    params: LazyLock::new(&Vec::new),
    returns: LazyLock::new(&|| CastInfo::Any),
};

/// The content that stands where a request's content goes.
pub(super) fn probe() -> Value {
    Value::Content(ContextElem::new(Func::from(&PROBE)).pack())
}

/// The font is the one Typst takes for the vertical metrics of text without
/// glyphs (`ShapedText::measure` in typst-layout's `inline/shaping.rs`): the
/// first family of the style that the font book has a font for, in the
/// style's variant, instantiated at its size with its variations. The record
/// starts with the probe's own function, which no Typst code can name, so
/// metadata that the request's code places is never mistaken for it.
fn metrics(engine: &mut Engine, context: Tracked<Context>, args: &mut Args) -> SourceResult<Value> {
    let span = args.span;
    args.take().finish()?;
    let styles = context.styles().at(span)?;
    let size = styles.resolve(TextElem::size);
    let variant = variant(styles);
    let variations = styles.get_cloned(TextElem::variations);
    let world = engine.world;
    let Some(font) = families(styles).find_map(|family| {
        world
            .book()
            .select(family.as_str(), variant)
            .and_then(|id| world.font(id))
            .map(|font| font.instantiate(variant, size, &variations))
    }) else {
        bail!(span, "the font book has no font of the text style");
    };
    let font = font.metrics();
    let lengths = [
        size,
        font.x_height.at(size),
        font.cap_height.at(size),
        font.ascender.at(size),
        font.descender.at(size),
    ];
    let mut record = vec![Value::Func(Func::from(&PROBE))];
    record.extend(lengths.map(|length| Value::Length(length.into())));
    Ok(Value::Content(
        MetadataElem::new(Value::Array(record.into_iter().collect())).pack(),
    ))
}

/// The metrics that the first probe in `frame` recorded, in paint order.
pub(super) fn read(frame: &Frame) -> Option<TypstTextMetrics> {
    frame.items().find_map(|(_, item)| match item {
        FrameItem::Group(group) => read(&group.frame),
        FrameItem::Tag(Tag::Start(content, _)) => recorded(content),
        _ => None,
    })
}

fn recorded(content: &Content) -> Option<TypstTextMetrics> {
    let Value::Array(record) = &content.to_packed::<MetadataElem>()?.value else {
        return None;
    };
    let [Value::Func(marker), size, x_height, cap_height, ascender, descender] = record.as_slice()
    else {
        return None;
    };
    if *marker != &PROBE {
        return None;
    }
    let points = |value: &Value| match value {
        Value::Length(length) => Some(length.abs.to_pt()),
        _ => None,
    };
    Some(TypstTextMetrics {
        size_pt: points(size)?,
        x_height_pt: points(x_height)?,
        cap_height_pt: points(cap_height)?,
        ascender_pt: points(ascender)?,
        descender_pt: points(descender)?,
    })
}
