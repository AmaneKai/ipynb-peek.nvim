; extends

; Plain markdown text reads as text, not as a comment; markdown captures from
; the injected tree still win over it.
((comment) @ipynb_peek.markdown
  (#ipynb-peek-markdown? @ipynb_peek.markdown "body")
  (#ipynb-peek-markdown-range! @ipynb_peek.markdown "text"))

((comment) @conceal
  (#ipynb-peek-markdown? @conceal "prefix")
  (#ipynb-peek-markdown-range! @conceal "prefix")
  (#set! conceal ""))
