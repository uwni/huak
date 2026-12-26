// Shared paged and HTML styles for huak doc. The standalone preview at
// the end is stripped from the preamble embedded by the generator.
#let is_html = sys.inputs.at("huak-target", default: "paged") == "html"
// Match the unstyled typ[] used by the drawings, including math and raw.
// The smaller size is shared by plot ticks, component labels and page furniture.
#let body-size = 11pt
#let note-size = 9pt
#let ink = rgb("#212121")
#let accent = rgb("#3157a4")
#let quiet = rgb("#535f6b")
#let hairline = 0.4pt + rgb("#cbd3db")
#let paper = rgb("#f3f5f7")
#let inset = 8pt
#let gutter = 12pt
#let margins = (x: 19mm, top: 19mm, bottom: 18mm)
#let text-height = 297mm - margins.top - margins.bottom
#let mark(path) = label("huak-" + path)
#let mono(code) = raw(lang: "huak", code)

#let listing(code) = {
  set par(leading: 3pt)
  raw(block: true, lang: "huak", code)
}

#let huak_code(code) = if is_html { listing(code) } else {
  block(width: 100%, fill: paper, inset: inset, listing(code))
}

// Only the columns adapt. Measure outside the available region: a PDF image
// laid out in a narrow column would otherwise silently shrink to fit.
#let huak_example(code, asset) = {
  let graphic = if type(asset) == str { image(asset) } else { asset }
  if is_html {
    html.elem("div", attrs: (class: "example"), {
      huak_code(code)
      html.elem("div", attrs: (class: "drawing"), graphic)
    })
  } else {
    layout(area => {
      let art = measure(graphic)
      assert(art.width <= area.width and art.height <= text-height,
        message: "Drawing " + repr(art.width) + " × " + repr(art.height)
          + " exceeds the available " + repr(area.width) + " × " + repr(text-height)
          + ". Reduce the canvas or split the example at the source.")
      let original = block(width: art.width, height: art.height,
        above: 0pt, below: 0pt, breakable: false, graphic)
      let code-size = measure(listing(code))
      let needed = code-size.width + 2 * inset
      let room = area.width - art.width - gutter
      let pair = needed <= room
      let height = code-size.height + 2 * inset + if pair { 0pt } else { gutter + art.height }
      block(width: 100%, breakable: height > text-height, above: 6pt, below: 8pt, {
        if pair {
          let column = calc.min(room, calc.max(needed, area.width * 0.52))
          grid(columns: (column, 1fr), column-gutter: gutter,
            align: (left + horizon, center + horizon), huak_code(code), original)
        } else {
          huak_code(code)
          v(gutter)
          align(center, original)
        }
      })
    })
  }
}

// Keep short comparisons, module introductions and small field tables intact.
// Taller content can flow across pages, even when it contains examples.
#let huak_group(body) = if is_html {
  body
} else {
  layout(size => {
    let height = measure(width: size.width, body).height
    block(breakable: height > size.height / 2, body)
  })
}

#let huak_fields(fields) = if fields.len() != 0 {
  huak_group(table(
    columns: (49%, 51%), stroke: (x: none, y: hairline),
    inset: (x: 5pt, y: 4pt),
    table.header([*Field and default*], [*Meaning*]),
    ..fields.map(f => (
      {
        mono(f.name + ": " + f.type)
        if f.positional [ #text(size: note-size, fill: quiet)[positional]]
        if f.default != none {
          linebreak()
          text(fill: quiet, mono("= " + f.default))
        }
      },
      f.doc,
    )).flatten(),
  ))
}

#let huak_commands(commands) = if commands.len() != 0 {
  block(sticky: true, above: 7pt, below: 3pt, text(weight: "bold", fill: quiet)[Block commands])
  for c in commands {
    let syntax = mono(if c.signature == none { c.syntax } else { c.signature })
    if is_html {
      par(syntax)
      c.doc
    } else {
      block(width: 100%, inset: (left: 8pt, y: 2pt), stroke: (left: 1pt + accent), {
        text(fill: accent, syntax)
        if c.doc != [] {
          parbreak()
          c.doc
        }
      })
    }
  }
}

#let huak_item(
  level: 2, name: "", path: "", kind: "", signature: "", reference: none,
  mixfix: (), doc: none, fields: (), commands: (),
) = {
  let module = kind == "module" and reference == none
  let title = if module and path != "" { path } else { name }
  let anchor = if path != "" { mark(path) }
  let target = if reference != none { link(mark(reference), mono(reference)) }
  let declaration = if fields.len() > 0 { "struct " + name } else { signature }
  let forms = if mixfix.len() > 0 { mono(mixfix.join("\n")) }
  let entry = heading(level: calc.min(level, 6), outlined: module or level == 2,
    bookmarked: true, title)
  if is_html {
    [#entry#anchor]
    if target != none { [See #target] }
    else if not module { raw(block: true, lang: "huak", declaration) }
    if forms != none { par(forms) }
  } else {
    show heading: it => {
      if module {
        block(width: 100%, above: 16pt, below: 6pt, sticky: true, inset: (top: 6pt),
          stroke: (top: 1pt + accent),
          text(size: 17pt, fill: accent, weight: "bold", mono(title)))
      } else if target != none {
        block(above: 5pt, below: 3pt, sticky: doc != none or forms != none)[
          #text(weight: "bold", mono(name)) #text(fill: accent)[→ #target]
        ]
      } else {
        block(width: 100%, above: 11pt, below: 4pt, sticky: doc != none or fields.len() > 0 or forms != none, {
          set par(leading: 3pt)
          text(size: body-size, weight: "bold", fill: ink, mono(declaration))
        })
      }
    }
    [#entry#anchor]
    if forms != none {
      block(above: 2pt, below: 3pt, sticky: doc != none, text(fill: accent, forms))
    }
  }
  if doc != none {
    if is_html { doc }
    else if fields.len() > 0 { block(sticky: true, doc) }
    else if doc.has("children") and doc.children.any(it => it.func() == parbreak) {
      huak_group(doc)
    }
    else { doc }
  }
  huak_fields(fields)
  huak_commands(commands)
}

#let huak_modules() = if not is_html {
  context {
    if query(heading.where(outlined: true)).len() >= 10 { pagebreak(weak: true) }
  }
}

#let huak_doc(
  name: "", version: none, description: none, license: none, repository: none, body,
) = {
  set document(title: name)
  let metadata = {
    if description != none { par(description) }
    if license != none { par(license) }
    if repository != none { par(link(repository)) }
  }
  if is_html {
    html.elem("style", "
      body { max-width: 172mm; margin: 2em auto; padding: 0 1em;
             font: " + repr(body-size) + "/1.4 'Libertinus Serif', serif; color: " + ink.to-hex() + " }
      math { font-family: 'New Computer Modern Math', math }
      a, h2 { color: " + accent.to-hex() + " }
      code { font: " + repr(body-size * 0.8) + "/1.3 'DejaVu Sans Mono', monospace }
      pre { background: " + paper.to-hex() + "; padding: " + repr(inset) + "; overflow-x: auto; line-height: 1.15 }
      .example { display: flex; flex-wrap: wrap; align-items: center;
                 gap: " + repr(gutter) + "; margin-block: 1em }
      .example pre { flex: 1 1 auto; margin: 0 }
      .drawing { flex: 1 1 auto; text-align: center; overflow-x: auto }
      .drawing img { display: block; margin: auto; max-width: none }
    ")
    heading(level: 1, name)
    if version != none [v#version]
    metadata
    body
  } else {
    set page(
      paper: "a4", margin: margins,
      header: context {
        let page-number = here().page()
        if page-number > 1 {
          set text(size: note-size, fill: quiet)
          // A section starting at the top of the text area already owns this
          // page even though its heading comes after the header in the flow.
          let active = none
          for chapter in query(heading.where(outlined: true)) {
            let loc = chapter.location()
            if loc.page() > page-number { break }
            if loc.page() == page-number and loc.position().y > margins.top + 1pt { break }
            active = chapter.body
          }
          [#name #h(1fr) #active]
        }
      },
      footer: context {
        set text(size: note-size, fill: quiet)
        line(length: 100%, stroke: hairline)
        [Huak #h(1fr) #counter(page).display("1 / 1", both: true)]
      },
    )
    set text(size: body-size, fill: ink)
    set par(leading: 4.2pt, spacing: 5pt)
    show link: set text(fill: accent)
    text(size: note-size, fill: accent, tracking: 1.5pt, weight: "bold")[API REFERENCE]
    heading(level: 1, outlined: false, text(size: 25pt, fill: ink, name))
    if version != none [v#version]
    metadata
    context {
      let chapters = query(heading.where(outlined: true))
      if chapters.len() >= 2 {
        v(6pt)
        grid(columns: (1fr, 1fr), column-gutter: 24pt, row-gutter: 0pt,
          ..chapters.map(ch => link(ch.location(), block(
            width: 100%, stroke: (bottom: hairline), inset: (y: 5pt),
          )[#ch.body #h(1fr) #text(fill: quiet, size: note-size)[#ch.location().page()]])))
        v(8pt)
      }
    }
    body
  }
}

// @huak-doc-preview
#show: huak_doc.with(
  name: "huak-template-preview",
  version: "0.1.0",
  description: "Standalone preview of the Huak documentation template.",
  license: "MIT",
  repository: "https://example.com/huak",
)

Overview text with inline `code` and math $a^2 + b^2 = c^2$.

#huak_item(
  level: 2,
  name: "Badge",
  kind: "struct",
  signature: "struct Badge(\n    radius: length = 6pt,\n)\n    fill: color = rgb(0.2, 0.4, 0.8)\nend",
  mixfix: ("badge radius <radius>",),
  doc: [
    A styled circular badge with area $pi r^2$.

    #huak_example(
      "import paint.*\ndefault picture(40pt, 40pt)",
      circle(radius: 16pt, fill: accent),
    )
  ],
  fields: (
    (name: "radius", type: "length", default: "6pt", positional: true, doc: [Radius of the circle.]),
    (name: "fill", type: "color", default: "rgb(0.2, 0.4, 0.8)", positional: false, doc: [Fill color.]),
  ),
)

#huak_item(
  level: 2,
  name: "drawing",
  kind: "expand_block",
  signature: "expand_block drawing(target: picture) -> picture",
  doc: [Build a picture by appending objects inside the block.],
  commands: (
    (syntax: "+ <source>", signature: none, doc: [Append an object to `target`.]),
    (syntax: "draw <curve> with <pen>", signature: none, doc: [Construct a stroked path object.]),
  ),
)
