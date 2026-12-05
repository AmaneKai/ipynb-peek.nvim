// Build: make diagram
// Keep the page narrower than 600pt, so GitHub shows it without shrinking it.
#import "@preview/fletcher:0.5.8": diagram, node, edge

#set page(width: auto, height: auto, margin: 12pt, fill: white)
#set text(font: "Libertinus Serif", size: 12pt, fill: black)

#let file(s) = text(font: "DejaVu Sans Mono", size: 9.5pt, s)
#let small(s) = text(size: 11pt, style: "italic", s)

#diagram(
  node-stroke: 1pt,
  edge-stroke: 1pt,
  node-corner-radius: 0pt,
  node-inset: 9pt,
  spacing: (24mm, 16mm),

  node((1, 0), [Notebook \ #file(".ipynb")], name: <nb>),
  node((1, 1), [Neovim plugin \ #file("lua/ipynb-peek/")], name: <plugin>),
  node((1, 2), [Python server \ #file("server.py")], name: <server>),
  node((0, 2), [Jupyter \ kernel], name: <kernel>),
  node((2, 2), [Browser \ preview], name: <browser>),
  node((1, 3), [Analysis and HTML \ #file("dag.py, render.py")], name: <lib>),

  edge(<nb>, <plugin>, "-|>", small[read], shift: 7pt, label-side: left),
  edge(<plugin>, <nb>, "-|>", small[write], shift: 7pt, label-side: left),
  edge(<plugin>, <server>, "-|>", small[commands], shift: 7pt, label-side: left),
  edge(<server>, <plugin>, "-|>", small[events], shift: 7pt, label-side: left),
  edge(<server>, <kernel>, "-|>", small[code], shift: 6pt, label-side: left),
  edge(<kernel>, <server>, "-|>", small[outputs], shift: 6pt, label-side: left),
  edge(<server>, <browser>, "-|>", small[HTML], shift: 6pt, label-side: left),
  edge(<browser>, <server>, "-|>", small[actions], shift: 6pt, label-side: left),
  edge(<server>, <lib>, "<|-|>", small[calls], label-side: left),
)
