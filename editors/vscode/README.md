# Huak for VS Code

Provides `.huak` syntax highlighting and connects the native `huak-lsp` server for diagnostics, completion, hover, Go to Definition, formatting and matching block labels beside `end`. Inlay labels link to the opening keyword and do not change source. VS Code's existing inlay hint preferences apply.

Use **Go to Definition** (F12) or Ctrl/Cmd-click on a user symbol to open its declaration. Navigation follows scoped imports, aliases and re-exports to their original source, including unsaved open modules. Standard-library declarations open in read-only `huak-stdlib:` documents supplied by the installed server, so navigation also works outside the Huak repository. Native functions and embedded Typst symbols have no Huak body to open; re-exporting a native function does not fabricate one.

Variables use `:=` for declaration and `=` for reassignment. Navigation and completion follow lexical function, branch, loop and drawing scopes, including local shadowing. The formatter spaces both operators; `name := value` is not a type annotation.

Struct declarations, qualified type annotations, fields and named arguments participate in navigation and hover. Field completion follows declared types, constructors and simple aliases; constructor and function calls offer named parameters. The formatter indents `struct` blocks and formats dictionary entries and named arguments while preserving Typst content. Completion includes the basic prelude and constructors, plus the default native namespaces `math`, `geometry`, `projection`, `color`, `gradient`, `pen`, `transform`, `picture`, `object`, `text`, `animation` and `solver`. Use `math.sin(...)`, `geometry.circle(...)` or `pen.pencircle(...)` directly; select members with ordinary imports when unqualified calls are useful. Local data or namespace bindings shadow the corresponding default namespace. `paint` supplies source-defined drawing strategies and call forms.

Function call forms use `mixfix` declarations: `mixfix(f) f _ in unary` places the head first, and `mixfix(f) _ f _ in addition` adds a left operand. Mixfix labels such as `center` and `radius` remain ordinary identifiers; their meaning and diagnostics come from the same native frontend used by the CLI. The formatter preserves the declared words and parameter slots.

The name in parentheses selects the function. Everything before `in` that follows the closing parenthesis is the call template. For example, `mixfix(joined) _ & _ in concatenation` makes `a & b` call `joined(a, b)`. Importing `paint.joined as glue` gives you `glue(a, b)` and the same `a & b` syntax. Words such as `as` can appear literally in a template.

With `import object as objects`, the declaration `mixfix(objects.draw) draw _ with _ in logical_or` makes `draw curve with ink` call `objects.draw(curve, ink)`. The module name resolves where the template is declared. Use a local binding for partial application, as in `add := insert.with(target)` followed by `mixfix(add) + _ in insertion`.

The standard `drawing` block provides the `draw curve with ink` and `fill curve` templates. For ordinary calls such as `draw(curve, ink)` or `label(body, position)`, import the functions in the script or use their qualified `object` names.

Format Document uses the same native formatter as `huak-fmt`: assignments and comparisons receive spaces, commas are followed by one space, and nested blocks and multiline argument/list contents are indented. The editor's tab size and spaces-or-tabs setting are respected. Strings, comments and embedded Typst stay unchanged; the distinction between `foo(...)` and the spaced prefix form `foo (...)` is preserved.

TextMate colors function declarations and adjacent calls such as `foo(...)`. The server supplies semantic overlays for mixfix declarations and calls: function heads use `function`, template words use `keyword`, argument variables use `variable`, namespace qualifiers use `namespace`, and declaration slots use `operator`. For example, the two occurrences of `center` in `circle with center center radius r` are a template word and a variable. Classification follows the shared AST, including nested calls, scoped declarations and imported aliases from unsaved open modules. Strings, comments and embedded Typst are excluded; incomplete syntax falls back to lexical colors.

Colors follow the editor theme. Enable `editor.semanticHighlighting.enabled` if the theme leaves semantic highlighting off. After updating `huak-lsp`, run **Huak: Restart Language Server**; the existing language client discovers semantic token support from the server.

Type names are highlighted in declaration annotations and function results. The same words can be ordinary values: for example, the parameter and body reference named `color` in `fn marker(color: color)` stay variable-colored, and range/slice endpoints are not mistaken for annotations.

The extension uses its bundled ReleaseFast tools for preview, export and language services. Explicit **Huak: Server Path**, **Huak: Executable Path** and **Huak: Libtypst Path** settings take precedence. Clear previous overrides to follow extension updates. Relative paths resolve against the workspace folder. In a development extension without a bundle, the tools come from the workspace's `zig-out/bin/` or PATH and libtypst can also come from a Cargo build.

## Live preview

Use the preview button in a Huak editor's title bar, or **Huak: Render / Preview**. The extension saves the selected file before starting native `huak watch`; subsequent updates follow saved source and imported files. It does not change auto-save preferences. The default picture is selected when present; otherwise a single picture is automatic and multiple pictures use a picker. The default is marked on its named picture's row when the server proves they are the same binding; anonymous defaults appear as **Default picture**. Display labels are separate from canonical CLI selectors, so renaming a row never redirects rendering. **Huak: Choose Preview Output** changes the picture. Optional `huak.preview.parameters` supplies declared script parameters. `huak.preview.fontPaths` adds font directories (`--font-path`, scanned with their subdirectories) and `huak.preview.systemFonts` adds the fonts installed on the system (`--system-fonts`); both apply to preview and export. A preview session scans fonts once; restart the preview after changing these settings or installing fonts.

The preview displays the exported SVG as an image, including native SVG animation. Native watch publishes complete output files atomically and retains the last successful file on a failed build; the extension displays that file directly. Failed builds show their error while retaining that image. **Huak: Stop Preview** stops rendering and retains the image; closing the preview stops its process and removes temporary files. Restart keeps the selected picture and its last successful image. Restart the preview after changing renderer paths or parameters. Preview uses the CLI's structured JSONL events and LSP output discovery; it does not parse Huak source or watch files itself.

Use **−**, **+** or **Ctrl/Cmd + scroll** to zoom. The zoom menu offers **Fit to view** and magnifications from **25%** to **800%**. At **100%** the SVG uses its intrinsic size. Saved edits keep the current zoom.

Choose **Export…** in the preview or **Huak: Export Picture…** in the editor and select **SVG** or **PDF**. The preview exports the selected picture with its render settings. From the editor you can choose among multiple pictures. For `diagram.huak`, the default picture saves beside the source as `diagram.svg` or `diagram.pdf`; a named picture such as `detail` saves as `diagram.detail.svg` or `diagram.detail.pdf`. The extension saves edits before rendering and asks before replacing an existing file.

Typst code reads Huak values as `huak.name`, `typ.module[…]` makes a Typst module from the content of a Typst file, `typ.show theme.style` applies a module's function around `typ` content, and `typ.metrics` reads the metrics of the font that `typ` content starts in. Go to Definition and hover work on the Huak names of a `typ.show` path and on each `huak.name` read inside Typst code; the rest of the Typst source stays opaque to Huak tooling. The native compiler finds and validates these reads; the extension does not mirror that logic.

Embedded `typ[…]` and `typ.module[…]` highlighting reuses the Typst grammar supplied by Tinymist when installed. It does not parse or evaluate Typst independently.

## Installation and native verification

Run `zig build vscode-install` from the repository root to build and install the extension in the default VS Code profile. To target an existing named profile, run `zig build vscode-install -Dvscode-profile="Work"`. Repeating the command updates both the extension and its engine, even at the same extension version. It leaves your VS Code settings and workspace binaries unchanged.

Both `vscode-install` and `vscode-package` build the host desktop runtime in a separate prefix with ReleaseFast, independent of the outer build's optimization mode. The VSIX contains `huak` (with OCCT 3D projection statically linked), `huak-lsp`, `huak-fmt`, libtypst and the OCCT license files. Use `-Dlibtypst=/absolute/path/to/library` to supply a prebuilt libtypst.

Packaging requires the desktop build toolchain and `zip`. Installation also needs `code` on PATH. Run `zig build vscode-package` to produce `zig-out/huak.vsix` without installing it. Use the package on a matching OS and architecture. To install a prebuilt release, run `code --install-extension huak-0.2.8.vsix`.

Run **Developer: Reload Window** after updating an active extension. `zig build test -Dsuite=tools` exercises the native language server and formatter. `zig build test -Dsuite=vscode` uses `unzip` and `diff` to check the packaged runtime and renders a 3D example from the extracted VSIX.

`huak/outputs` returns entries such as `{ "name": "default", "label": "chart", "default": true }`. `label` is display text; `name` always supplies the CLI selector, including webview restart commands. Older servers without `label` remain usable. If a later assignment changes a named binding, or the server cannot prove the alias, the default snapshot and named picture remain separate choices; the client never merges them by their names.
