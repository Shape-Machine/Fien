; Adapted from nvim-treesitter (Apache-2.0), https://github.com/nvim-treesitter/nvim-treesitter
(tag_name) @tag
(erroneous_end_tag_name) @tag.error
(doctype) @constant
(attribute_name) @attribute
(attribute_value) @string
(comment) @comment

[
  "<"
  ">"
  "</"
  "/>"
] @punctuation.bracket

[
  (directive)
  (directive_start)
  (directive_end)
] @tag

[
  (php_tag)
  (php_end_tag)
  "{{"
  "}}"
  "{!!"
  "!!}"
  "("
  ")"
] @punctuation.bracket
