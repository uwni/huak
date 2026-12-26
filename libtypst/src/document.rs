//! Full document compilation, including upstream introspection convergence.
use typst_html::{HtmlDocument, HtmlOptions};
use typst_layout::PagedDocument;

use crate::context::Context;
use crate::diagnostics::Report;
use crate::error::Error;

pub(crate) struct Document {
    pub(crate) document: PagedDocument,
}

impl Context {
    pub(crate) fn compile(
        &self,
        source: &str,
        source_name: &str,
    ) -> Result<(Document, Report), Error> {
        let world = self.world(source, source_name)?;
        let result = typst_core::compile::<PagedDocument>(&world);
        let mut report = Report::from_native(&world, &result.warnings, usize::MAX);
        match result.output {
            Ok(document) => Ok((Document { document }, report)),
            Err(errors) => {
                report.merge(Report::from_native(&world, &errors, usize::MAX));
                Err(Error::compile(report))
            }
        }
    }

    pub(crate) fn compile_html(
        &self,
        source: &str,
        source_name: &str,
    ) -> Result<(Vec<u8>, Report), Error> {
        if !self.resources.html_enabled {
            return Err(Error::invalid(
                "HTML compilation requires a context created with TYPST_CONTEXT_HTML",
            ));
        }
        let world = self.world(source, source_name)?;
        let result = typst_core::compile::<HtmlDocument>(&world);
        let mut report = Report::from_native(&world, &result.warnings, usize::MAX);
        let document = match result.output {
            Ok(document) => document,
            Err(errors) => {
                report.merge(Report::from_native(&world, &errors, usize::MAX));
                return Err(Error::compile(report));
            }
        };
        let html = typst_html::html(&document, &HtmlOptions::default()).map_err(|errors| {
            report.merge(Report::from_native(&world, &errors, usize::MAX));
            Error::compile(report.clone())
        })?;
        Ok((html.into_bytes(), report))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[test]
    fn documents_compile_imports_inputs_and_multiple_pages() {
        let context = Context::new(
            vec![],
            vec![],
            vec![
                ("parts/title.typ".into(), b"#let title = [Imported title]".to_vec()),
                ("icon.svg".into(), br##"<svg xmlns="http://www.w3.org/2000/svg" width="12" height="8"><rect width="12" height="8" fill="#2966cc"/></svg>"##.to_vec()),
            ],
            typst_core::foundations::dict! { "name" => "reader", "count" => 3i64 },
            0,
        )
        .unwrap();
        let (document, _) = context.compile(
            "#import \"parts/title.typ\": title\n#set heading(numbering: \"1.\")\n= #title <title>\nHello #sys.inputs.name\n#image(\"icon.svg\", width: 12pt)\nSee @title.\n#pagebreak()\n$ x^2 $",
            "book.typ",
        ).unwrap();
        assert_eq!(document.document.pages().len(), 2);
        let resources = Arc::downgrade(&context.resources);
        drop(context);
        assert!(resources.upgrade().is_none());
        let svg = typst_svg::svg(&document.document.pages()[0], &Default::default());
        assert!(svg.starts_with("<svg"));
        assert!(svg.contains("<use"));
        let pdf = typst_pdf::pdf(&document.document, &Default::default()).unwrap();
        assert!(pdf.starts_with(b"%PDF-"));
    }

    #[test]
    fn a_failed_document_does_not_poison_later_jobs() {
        let context = Context::new(vec![], vec![], vec![], Default::default(), 0).unwrap();
        let failure = context.compile("#unknown_value", "broken.typ");
        assert!(failure.is_err());
        let (document, _) = context.compile("Recovered", "valid.typ").unwrap();
        assert_eq!(document.document.pages().len(), 1);
    }

    #[test]
    fn html_compilation_renders_mathml_and_memory_assets() {
        let context = Context::new(
            vec![],
            vec![],
            vec![(
                "icon.svg".into(),
                br##"<svg xmlns="http://www.w3.org/2000/svg" width="12" height="8"><rect width="12" height="8" fill="#2966cc"/></svg>"##
                    .to_vec(),
            )],
            Default::default(),
            crate::abi::TYPST_CONTEXT_HTML,
        )
        .unwrap();
        let (bytes, _) = context
            .compile_html("= Title\n$ x^2 + y^2 $\n#image(\"icon.svg\")", "doc.typ")
            .unwrap();
        let html = std::str::from_utf8(&bytes).unwrap();
        assert!(html.starts_with("<!DOCTYPE html>"));
        assert!(html.contains("<h2") || html.contains("<h1"));
        assert!(html.contains("<math"));
        assert!(html.contains("data:image/svg+xml") || html.contains("<svg"));
    }

    #[test]
    fn html_compilation_requires_html_context_flag() {
        let context = Context::new(vec![], vec![], vec![], Default::default(), 0).unwrap();
        let err = context.compile_html("Hello", "doc.typ").unwrap_err();
        assert_eq!(err.status, crate::abi::TYPST_INVALID_ARGUMENT);
        assert!(err.report.entries[0].message.contains("TYPST_CONTEXT_HTML"));
    }
}
