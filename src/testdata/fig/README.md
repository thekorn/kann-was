# Figma export fixtures

Real `.fig` files saved from Figma with File > Save local copy. They come from the test data of [sketch-hq/fig2sketch](https://github.com/sketch-hq/fig2sketch/tree/b2166405694b63838aa8c796a2382116dfe2916b/tests/data) at commit `b2166405`, under the MIT license in `LICENSE` (Copyright (c) 2022 Sketch B.V. and contributors). They are unchanged.

| File | Format | Contents |
|---|---|---|
| `structure.fig` | version 48, deflate chunks | 26 nodes on one page and the internal page; a component "Component 1" (1:37) with a rectangle and the text "ABC", two instances of it, one overriding the text to "XYZ" and one the rectangle's fill to red; two image fills, with 3 files in `images/`; vector paths, nested groups |
| `prototyping_swaps_and_instances.fig` | version 106, deflate schema, Zstandard data | 23 nodes; a component "Card" (18:65) with three instances; seven texts; linear gradient fills |
| `prototyping.fig` | version 106, Zstandard data | 67 nodes on two pages ("Scrolling", "Overlays"), a section, frames and rectangles |
| `prototyping_components.fig` | version 101, Zstandard data | 10 nodes; two components on "Page 2", an ellipse, a text |

SHA-256:

```text
2625997d999ecec64de7f8f8c2e4c57a714f1006e362ba79a118ae9606113b50  structure.fig
ee6be08d435d833fa3c399b369acab370faa385ad6456fe2599fdfd1e6207315  prototyping_swaps_and_instances.fig
90607b4ccea74b90da359b9888c57cb2e023832b67eefdf3d1c3493f16f6e818  prototyping.fig
e9d442674128cfdbd5ac4c5a74d329d9cefcd388fd16165d3e47550739cc01cb  prototyping_components.fig
```
