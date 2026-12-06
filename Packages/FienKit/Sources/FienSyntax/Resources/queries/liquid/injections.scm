; Adapted from nvim-treesitter (Apache-2.0), https://github.com/nvim-treesitter/nvim-treesitter
((template_content) @injection.content
  (#set! injection.language "html")
  (#set! injection.combined "true"))

; TODO we can switch to quantifiers once neovim 0.10 becomes stable
(javascript_statement
  (js_content) @injection.content
  (#set! injection.language "javascript")
  (#set! injection.combined "true"))

(schema_statement
  (json_content) @injection.content
  (#set! injection.language "json")
  (#set! injection.combined "true"))

(style_statement
  (style_content) @injection.content
  (#set! injection.language "css")
  (#set! injection.combined "true"))

((front_matter) @injection.content
  (#set! injection.language "yaml"))
