// Shared paged and HTML styles for huak doc. The standalone preview at
// the end is stripped from the preamble embedded by the generator.
#let is_html = sys.inputs.at("huak-target", default: "paged") == "html"
#let ink = rgb("#182e42")
#let accent = rgb("#116c6d")
#let quiet = rgb("#526779")
#let hairline = 0.45pt + rgb("#ccd9df")
#let paper = rgb("#f2f6f8")
#let mark(path) = label("huak-" + path)
#let mono(code) = raw(lang: "huak", code)

#let huak_code(code) = if is_html {
  raw(block: true, lang: "huak", code)
} else {
  block(width: 100%, fill: paper, inset: 8pt, radius: 2pt,
    breakable: code.split("\n").len() > 36,
    text(size: 10pt, raw(block: true, lang: "huak", code)))
}

#let huak_example(code, asset) = {
  let graphic = if type(asset) == str {
    if is_html { image(asset) } else { image(asset, width: 100%) }
  } else { asset }
  if is_html {
    huak_code(code)
    graphic
  } else {
    let lines = code.split("\n")
    let wide = lines.any(line => line.len() > 56)
    block(width: 100%, breakable: lines.len() > 36, stroke: hairline, radius: 2pt, {
      let source = block(width: 100%, fill: paper, inset: 8pt, {
        set par(leading: 3pt)
        text(size: 10pt, raw(block: true, lang: "huak", code))
      })
      if wide {
        source
        align(center, block(width: 55%, inset: 8pt, graphic))
      } else {
        grid(columns: (61%, 39%), align: (horizon, horizon),
          source, block(width: 100%, inset: 9pt, graphic))
      }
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
        if f.positional [ #text(size: 8pt, fill: quiet)[positional]]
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
          text(size: 10.9pt, weight: "bold", fill: ink, mono(declaration))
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
    heading(level: 1, name)
    if version != none [v#version]
    metadata
    body
  } else {
    let top = 19mm
    set page(
      paper: "a4", margin: (x: 19mm, top: top, bottom: 18mm),
      header: context {
        let page-number = here().page()
        if page-number > 1 {
          set text(size: 8pt, fill: quiet)
          // A section starting at the top of the text area already owns this
          // page even though its heading comes after the header in the flow.
          let active = none
          for chapter in query(heading.where(outlined: true)) {
            let loc = chapter.location()
            if loc.page() > page-number { break }
            if loc.page() == page-number and loc.position().y > top + 1pt { break }
            active = chapter.body
          }
          [#name #h(1fr) #active]
        }
      },
      footer: context {
        set text(size: 8pt, fill: quiet)
        line(length: 100%, stroke: hairline)
        [Huak #h(1fr) #counter(page).display("1 / 1", both: true)]
      },
    )
    set text(size: 10.3pt, fill: ink)
    set par(leading: 4.2pt, spacing: 5pt)
    show raw.where(lang: none): set text(size: 0.97em)
    show link: set text(fill: accent)
    text(size: 9pt, fill: accent, tracking: 1.5pt, weight: "bold")[API REFERENCE]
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
          )[#ch.body #h(1fr) #text(fill: quiet, size: 9pt)[#ch.location().page()]])))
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
      align(center, circle(radius: 16pt, fill: rgb("#3157a4"))),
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
