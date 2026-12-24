/**
 * Tree-sitter grammar for version 2 of the kann-was design format (`.kw` files, and `.kannwas` from before).
 *
 * It follows the parser in src/source.zig, but accepts any key, layer kind
 * and value where that parser checks them, so an editor can still highlight
 * a file the app would refuse.
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

// Names may contain `-`, as in `corner-radius`.
const IDENTIFIER = /[A-Za-z_][A-Za-z0-9_-]*/;

module.exports = grammar({
  name: 'kannwas',

  extras: $ => [/\s/, $.comment],

  word: $ => $.identifier,

  rules: {
    source_file: $ => seq(
      optional($.header),
      repeat(choice($.import, $.token_group, $.mode, $.artboard, $.layer, $.page)),
    ),

    // `page "Sign in" { artboard {…} card = frame {…} }`: one canvas of a
    // file with several. Imports, token groups and modes stay at the top
    // level, shared by every page; a file without pages is a single page.
    page: $ => seq('page', field('title', $.string), field('body', $.page_block)),

    page_block: $ => seq('{', repeat(choice($.artboard, $.layer)), '}'),

    // `import "library/button.kw" as Button`, or without `as` to use
    // the file's exported names unqualified.
    import: $ => seq(
      'import',
      field('path', $.string),
      optional(seq('as', field('alias', $.identifier))),
    ),

    // `kannwas 2`, the first line.
    header: $ => seq('kannwas', field('version', $.number)),

    // `colors = tokens { ink: #1F1B16, accent: coral }`
    token_group: $ => seq(
      optional('export'),
      field('name', $.identifier),
      '=',
      'tokens',
      field('body', $.token_block),
    ),

    token_block: $ => seq('{', commaOptional($.token_definition), '}'),

    token_definition: $ => seq(
      field('name', $.identifier),
      ':',
      field('value', $._value),
    ),

    // `dark = mode { colors.paper: #0F1A2A }`: other values for tokens.
    mode: $ => seq(
      optional('export'),
      field('name', $.identifier),
      '=',
      'mode',
      field('body', $.mode_block),
    ),

    mode_block: $ => seq('{', commaOptional($.mode_definition), '}'),

    mode_definition: $ => seq(
      field('token', $.reference),
      ':',
      field('value', $._value),
    ),

    artboard: $ => seq('artboard', field('body', $.block)),

    // `name = frame { ... }`, or an instance `name = frame : base { ... }`.
    layer: $ => seq(
      optional(field('variants', $.variants)),
      optional('export'),
      field('name', name($)),
      '=',
      field('kind', $.identifier),
      optional(seq(':', field('base', choice($.identifier, $.imported_name)))),
      field('body', $.block),
    ),

    block: $ => seq(
      '{',
      commaOptional(choice($.property, $.layer, $.override, $.thread)),
      '}',
    ),

    // A comment thread on the layer, or on one property: `thread fill {
    // resolved-by: "mia", resolved-at: "…" comment {by: "…", at: "…",
    // text: "…"} }`. `thread` names no child layer, so it is a keyword here.
    thread: $ => seq(
      'thread',
      optional(field('property', $.identifier)),
      field('body', $.thread_block),
    ),

    thread_block: $ => seq('{', commaOptional(choice($.property, $.thread_comment)), '}'),

    thread_comment: $ => seq('comment', field('body', $.block)),

    property: $ => seq(
      field('key', name($)),
      ':',
      field('value', $._value),
    ),

    // `@variants(danger, loading)` above a component: the instances of it
    // that are its variants.
    variants: $ => seq('@variants', '(', commaOptional(field('name', $.identifier)), ')'),

    // `label { contents: "OK" }` inside an instance; after
    // `@with-variant(Button.danger)`, a nested instance shown as that
    // variant of its component.
    override: $ => seq(
      optional(field('with_variant', $.with_variant)),
      field('name', name($)),
      field('body', $.block),
    ),

    with_variant: $ => seq(
      '@with-variant',
      '(',
      field('name', choice($.identifier, $.imported_name)),
      ')',
    ),

    _value: $ => choice(
      $.number,
      $.string,
      $.color,
      $.enum_literal,
      $.boolean,
      $.none,
      $.reference,
      // A token aliasing another token of its group.
      $.identifier,
    ),

    // `colors.ink`, or `Colors.colors.ink` for a group an import exports.
    reference: $ => choice(
      seq(
        field('group', $.identifier),
        token.immediate('.'),
        field('name', alias(token.immediate(IDENTIFIER), $.identifier)),
      ),
      seq(
        field('file', $.identifier),
        token.immediate('.'),
        field('group', alias(token.immediate(IDENTIFIER), $.identifier)),
        token.immediate('.'),
        field('name', alias(token.immediate(IDENTIFIER), $.identifier)),
      ),
    ),

    // `Button.quiet`: a component an import exports.
    imported_name: $ => seq(
      field('file', $.identifier),
      token.immediate('.'),
      field('name', alias(token.immediate(IDENTIFIER), $.identifier)),
    ),

    number: _ => /-?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?(px)?/,

    string: $ => seq(
      '"',
      repeat(choice(
        alias(token.immediate(prec(1, /[^"\\\n]+/)), $.string_content),
        $.escape_sequence,
      )),
      token.immediate('"'),
    ),

    escape_sequence: _ => token.immediate(/\\["\\ntr]/),

    // `#RGB`, `#RRGGBB` or `#RRGGBBAA`.
    color: _ => /#[0-9A-Za-z]+/,

    // `.center`
    enum_literal: _ => token(seq('.', IDENTIFIER)),

    boolean: _ => choice('true', 'false'),

    none: _ => 'none',

    identifier: _ => IDENTIFIER,

    comment: _ => token(seq('//', /[^\n]*/)),
  },
});

/**
 * The name of a layer, property or override, where `page` is still a name,
 * as in files from before pages.
 *
 * @param {GrammarSymbols<string>} $
 * @returns {RuleOrLiteral}
 */
function name($) {
  return choice($.identifier, alias('page', $.identifier));
}

/**
 * Items separated by commas, newlines or nothing, as the app's parser allows.
 *
 * @param {RuleOrLiteral} rule
 * @returns {RuleOrLiteral}
 */
function commaOptional(rule) {
  return repeat(choice(rule, ','));
}
