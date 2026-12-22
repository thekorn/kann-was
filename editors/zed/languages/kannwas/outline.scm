; Imports, token groups, the artboard and layers, nested as in the file,
; such as `card = frame` > `actions = frame` > `confirm = frame : button`.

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

(artboard "artboard" @name) @item

(layer
  "export"? @context
  name: (identifier) @name
  kind: (identifier) @context
  base: (identifier)? @context) @item

(override name: (identifier) @name) @item

(comment) @annotation
