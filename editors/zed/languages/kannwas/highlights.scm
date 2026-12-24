; Syntax highlighting for kann-was designs (.kw, or the older .kannwas), version 2.

(comment) @comment

[
  "kannwas"
  "import"
  "as"
  "export"
  "tokens"
  "mode"
  "artboard"
  "page"
  "thread"
  "comment"
] @keyword

; `= frame`, `= text`, `= ellipse`, and the component after `:`.
(layer kind: (identifier) @type)
(layer base: (identifier) @type)
(imported_name file: (identifier) @namespace)
(imported_name name: (identifier) @type)
; `@variants(danger)` and `@with-variant(Button.danger)` name components too.
[
  "@variants"
  "@with-variant"
] @attribute
(variants name: (identifier) @type)
(with_variant name: (identifier) @type)
(import alias: (identifier) @namespace)

; Names that the file defines.
(token_group name: (identifier) @namespace)
(mode name: (identifier) @namespace)
(token_definition name: (identifier) @constant)
(layer name: (identifier) @variable)
(override name: (identifier) @variable)

(property key: (identifier) @property)
(thread property: (identifier) @property)

; `colors.ink`, and a token aliasing another token of its group.
(reference file: (identifier) @namespace)
(reference group: (identifier) @namespace)
(reference name: (identifier) @constant)
(token_definition value: (identifier) @constant)

(header version: (number) @number)
(number) @number
(string) @string
; A page's title, after (string) so it wins.
(page title: (string) @title)
(escape_sequence) @string.escape
(color) @number
(enum_literal) @enum
(boolean) @boolean
(none) @constant.builtin

[
  "="
] @operator

[
  ":"
  ","
] @punctuation.delimiter

(reference "." @punctuation.delimiter)
(imported_name "." @punctuation.delimiter)

[
  "{"
  "}"
  "("
  ")"
] @punctuation.bracket
