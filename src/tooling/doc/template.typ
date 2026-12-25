// Huak documentation template for `huak doc`.
// Targets both paged PDF and HTML via `sys.inputs.at("huak-target", default: "paged")`.
// Open this file directly in VS Code / Tinymist to preview template changes live;
// everything from `// @huak-doc-preview` onward is stripped when embedded by `huak doc`.

#let is_html = sys.inputs.at("huak-target", default: "paged") == "html"

#let huak_badge(kind) = if is_html {
  raw(kind)
} else {
  box(
    fill: luma(240),
    inset: (x: 5pt, y: 2pt),
    radius: 3pt,
    text(size: 8pt, weight: "bold", fill: luma(70), kind),
  )
}

#let huak_sig(code) = if is_html {
  raw(block: true, lang: "huak", code)
} else {
  block(
    width: 100%,
    fill: luma(248),
    stroke: 0.5pt + luma(220),
    inset: 8pt,
    radius: 4pt,
    raw(block: true, lang: "huak", code),
  )
}

#let huak_code(code) = raw(block: true, lang: "huak", code)

#let huak_example(code, asset) = {
  let graphic = if type(asset) == str {
    if is_html { image(asset) } else { image(asset, width: 100%) }
  } else {
    asset
  }
  if is_html {
    raw(block: true, lang: "huak", code)
    graphic
  } else {
    block(
      width: 100%,
      breakable: false,
      stroke: 0.5pt + luma(220),
      radius: 4pt,
      inset: 8pt,
      grid(
        columns: (1.15fr, 1fr),
        gutter: 10pt,
        align: (top + left, horizon + center),
        raw(block: true, lang: "huak", code),
        graphic,
      ),
    )
  }
}

#let huak_mixfix(forms) = if forms.len() != 0 {
  [*Call forms:*]
  for form in forms {
    list.item(raw(form))
  }
}

#let huak_fields(fields) = if fields.len() != 0 {
  table(
    columns: (auto, auto, auto, 1fr),
    stroke: 0.4pt + luma(220),
    inset: 5pt,
    [*Field*], [*Type*], [*Default*], [*Description*],
    ..fields
      .map(f => (
        {
          raw(f.name)
          if f.positional [ #text(size: 8pt, fill: luma(110))[(pos)]]
        },
        raw(f.type),
        if f.default != none { raw(f.default) } else [—],
        f.doc,
      ))
      .flatten(),
  )
}

#let huak_commands(commands) = if commands.len() != 0 {
  [*Block commands:*]
  table(
    columns: (auto, auto, 1fr),
    stroke: 0.4pt + luma(220),
    inset: 5pt,
    [*Syntax*], [*Signature*], [*Description*],
    ..commands
      .map(c => (
        raw(c.syntax),
        if c.signature != none { raw(c.signature) } else [],
        c.doc,
      ))
      .flatten(),
  )
}

#let huak_item(
  level: 2,
  name: "",
  kind: "",
  signature: "",
  mixfix: (),
  doc: none,
  fields: (),
  commands: (),
) = {
  heading(level: calc.min(level, 6))[#raw(name) #h(6pt) #huak_badge(kind)]
  huak_sig(signature)
  huak_mixfix(mixfix)
  if doc != none { doc }
  huak_fields(fields)
  huak_commands(commands)
}

#let huak_doc(
  name: "",
  version: none,
  description: none,
  license: none,
  repository: none,
  body,
) = {
  set document(title: name)
  show: content => if is_html {
    content
  } else {
    set page(
      paper: "a4",
      margin: (x: 20mm, y: 20mm),
      numbering: "1",
    )
    set text(size: 10pt)
    set par(leading: 0.65em)
    content
  }

  heading(level: 1)[
    #name
    #if version != none [ #text(size: 0.65em, fill: luma(110))[v#version]]
  ]
  if description != none [
    #description
  ]
  if license != none or repository != none [
    #text(size: 9pt, fill: luma(100))[
      #if license != none [License: #license]
      #if license != none and repository != none [ | ]
      #if repository != none [Repository: #link(repository)[#repository]]
    ]
  ]
  if not is_html {
    outline(depth: 2, indent: auto)
  }
  body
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
  signature: "expand_block drawing(target: picture) -> unit",
  doc: [Build a picture by appending objects inside the block.],
  commands: (
    (syntax: "+ _", signature: "fn add(source: object) -> void", doc: [Append an object to `target`.]),
    (syntax: "draw _ with _", signature: none, doc: [Construct a stroked path object.]),
  ),
)
