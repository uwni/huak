use super::*;
use typst_core::layout::Em;

/// A face's vertical metrics as its tables give them, in points at `size`:
/// OS/2's x-height, cap height, typographic ascender and descender over the
/// head table's units per em, scaled with Typst's own length arithmetic,
/// which keeps lengths in 1/127 pt. `face` is the PostScript name of an
/// embedded font.
fn table(face: &str, size: f64) -> TypstTextMetrics {
    let font = typst_assets::fonts()
        .filter_map(|data| ttf_parser::Face::parse(data, 0).ok())
        .find(|font| {
            font.names().into_iter().any(|name| {
                name.name_id == ttf_parser::name_id::POST_SCRIPT_NAME
                    && name.to_string().as_deref() == Some(face)
            })
        })
        .expect("an embedded font has this PostScript name");
    let em = f64::from(font.units_per_em());
    let points = |units: i16| Em::from_units(units, em).at(Abs::pt(size)).to_pt();
    let ascender = font
        .typographic_ascender()
        .expect("the font has an OS/2 table");
    let descender = font
        .typographic_descender()
        .expect("the font has an OS/2 table");
    // A height that the font does not give is its ascender, as Typst reads it.
    let height = |units: Option<i16>| units.filter(|&units| units > 0).unwrap_or(ascender);
    TypstTextMetrics {
        size_pt: size,
        x_height_pt: points(height(font.x_height())),
        cap_height_pt: points(height(font.capital_height())),
        ascender_pt: points(ascender),
        descender_pt: points(descender),
    }
}

/// Options that apply the template `code` as the request's show rule.
fn shown(context: &Context, code: &'static str) -> Options<'static> {
    let template = TemplateSource {
        code,
        source_name: "rule.typ",
        ..Default::default()
    };
    let (rule, _) = context.template(template, Scope::new(), &[]).unwrap();
    Options {
        templates: vec![template],
        shows: vec![rule],
        ..Default::default()
    }
}

#[test]
fn text_metrics_are_the_table_values_of_the_style_font_at_its_size() {
    let context = Context::new(vec![], vec![], vec![], Default::default(), 0).unwrap();
    let read = |options| context.text_metrics(options).unwrap().0;
    // Typst's default text style.
    let plain = table("LibertinusSerif-Regular", 11.0);
    assert_eq!(read(Options::default()), plain);
    // Setup code styles what stands where the content goes.
    let setup = Options {
        setup_code: "set text(font: \"DejaVu Sans Mono\", size: 9pt)",
        setup_source_name: "setup.typ",
        ..Default::default()
    };
    assert_eq!(read(setup), table("DejaVuSansMono", 9.0));
    // A show rule's styles apply, and so does the weight `strong` adds.
    let strong = shown(&context, "body => { set text(size: 20pt); strong(body) }");
    assert_eq!(read(strong), table("LibertinusSerif-Bold", 20.0));
    // Styles inside a container the rule lays the content out in apply too.
    let boxed = "body => box(inset: 2pt, text(font: \"New Computer Modern\", body))";
    assert_eq!(read(shown(&context, boxed)), table("NewCM10-Regular", 11.0));
    // Metadata that the rule places itself is not the probe's record.
    let marked = "body => [#metadata((none, 1pt, 1pt, 1pt, 1pt, 1pt))#body]";
    assert_eq!(read(shown(&context, marked)), plain);
}

#[test]
fn text_metrics_need_laid_out_content_and_a_font() {
    let context = Context::new(vec![], vec![], vec![], Default::default(), 0).unwrap();
    let dropped = context
        .text_metrics(shown(&context, "body => []"))
        .err()
        .unwrap();
    assert_eq!(dropped.status, TYPST_COMPILE_FAILED);
    let bare = Context::new(
        vec![],
        vec![],
        vec![],
        Default::default(),
        TYPST_CONTEXT_NO_BUILTIN_FONTS,
    )
    .unwrap();
    let missing = bare.text_metrics(Options::default()).err().unwrap();
    assert_eq!(missing.status, TYPST_COMPILE_FAILED);
    assert!(missing
        .report
        .entries
        .iter()
        .any(|entry| entry.message.contains("no font of the text style")));
}
