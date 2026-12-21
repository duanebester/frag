# Field lab: bake curves once

Use the simplest representation that describes each part of an arena. Keep
the flexibility in the map compiler: emit triangles once at startup and
give Metal and the collision BVH the same surface. Neither needs to evaluate
a signed distance field (SDF) during play.

| Shape | Preferred authoring method | Why |
| --- | --- | --- |
| Floors, walls, boxes and ramps | Existing brushes | Exact planes and edges. A box takes 12 triangles. |
| Cylinders and simple arches | Parametric mesh | A radius and segment count already describe the curve. |
| Repeated curved profiles | Parametric mesh or local SDF | Extract a contour once and reuse it for multiple extrusions. |
| Intersecting cutouts and blended shapes | Candidate for local SDF extraction | Combining solids can be easier than constructing each intersection by hand. |

For example, a generator could subtract a tunnel and window openings from
one wall instead of positioning pieces around every opening. That is the
authoring benefit to test next. The current lab samples a **2D profile**
and extrudes it into an arch and curved cover. It does not implement general
3D boolean operations or Mote's Gaussian splat renderer.

## The mesh determines the cost after baking

Run `zig build field-lab -Doptimize=ReleaseFast`. The lab compares the same
fixed view, lighting and depth state across three paths. These are median
offscreen GPU times on an M2 Max over 64 draws after 16 warmups. They exclude
startup, readback, gameplay and presentation.

| Path | Triangles | 2560×1440 | 5120×2880 |
| --- | ---: | ---: | ---: |
| Parametric mesh | 846 | 0.182 ms | 0.199 ms |
| Mesh extracted from a 5 cm field | 1,638 | 0.193 ms | 0.212 ms |
| Direct Metal ray marching | 1 fullscreen triangle | 2.06 ms | 7.78 ms |

The extracted mesh took about 6% longer at 5K in this scene. Both meshes
use the same opaque shader. The extracted mesh has almost twice as many
triangles, so this comparison cannot isolate the cost of tessellation or
establish a general SDF penalty. Direct ray marching evaluates the field
per pixel every frame and took about 37 times as long as the extracted mesh
at 5K.

Before adopting a field brush, simplify the contour and compare both meshes
at matched silhouette error. Preserve hard corners and thin walls. Run
`zig build test` for shots 1 mm inside and outside the arch and player
clearance. The lab also compares sampled Metal depth with BVH rays. Add
moving peeks before relying on the result for competitive cover.
