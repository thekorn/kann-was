; Imports, token groups, pages, the artboard and layers, nested as in the
; file, such as `page "Sign in"` > `card = frame` > `confirm = frame : button`.

(import
  "import" @context
  path: (string) @name
  "as"? @context
  alias: (identifier)? @context) @item

(token_group
  "export"? @context
  name: (identifier) @name
  "tokens" @context) @item

(mode
  name: (identifier) @name
  "mode" @context) @item

(page
  "page" @context
  title: (string) @name) @item

(artboard "artboard" @name) @item

(layer
  "export"? @context
  name: (identifier) @name
  kind: (identifier) @context
  base: (identifier)? @context) @item

(override name: (identifier) @name) @item

(comment) @annotation
