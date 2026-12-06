; Adapted from nvim-treesitter (Apache-2.0), https://github.com/nvim-treesitter/nvim-treesitter
; <style> tags
((style_element
  (raw_text) @injection.content)
  (#set! injection.language "css"))

; <script> tags
((script_element
  (raw_text) @injection.content)
  (#set! injection.language "javascript")
  (#set! injection.include-children))
