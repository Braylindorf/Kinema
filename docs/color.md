# Color in Kinema

Kinema uses the three video-facing libraries in [PrismColor](https://github.com/Braylindorf/PrismColor).
SwiftPM pins a release and its revision in [Package.swift](../Package.swift) and
[Package.resolved](../Package.resolved). A build never depends on a sibling checkout.

## From file to frame

- **Input.** PrismColorVideo reads the file's Core Media color tags. KinemaCore maps them to
  the saved `ColorInfo` vocabulary. Untagged SD footage falls back to Rec. 601 and HD to Rec. 709.
  The decoded Core Video surface determines packing and range. Its chroma location and mastering
  metadata inform the render when available.
- **Conversion.** PrismColorMetal provides plane descriptions, signal transforms, transfer
  expressions and the fused video kernel. Metal reads the decoder's IOSurface directly. The
  native bi-planar draw uses Prism's matrix and chroma siting. Its bilinear sampler locates the
  same samples as the general conversion. Wide-gamut, sRGB and HDR sources go through a Prism
  conversion plan. PQ uses the mastering peak when available, up to 10,000 cd/m². HLG uses
  a 1,000 cd/m² reference display. Prism's BT.2390 maps both to 100 cd/m² SDR.
- **Working picture.** Effects see Rec. 709 code values in half-float RGBA. The compositor
  maintains premultiplied alpha and passes straight RGB to point corrections. Linear-light
  operations use Prism's transfer functions. The preview and exporter use the same compositor.
- **Grades.** `PrismGrade` maps saved controls to PrismColorCore operations. `GradeProgram`
  uses clamped ASC CDL for Levels and binds PrismColorMetal's generated code, immutable coefficients and LUT resources. A native
  layer with only exposure, contrast, pivot and saturation can fold the grade into the layer
  or encoder draw. The fused coefficients come from evaluating Prism's primary corrections on
  the origin and basis vectors. Kinema enables Metal fast math only for the three native
  grade draws that read integer Y′CbCr planes and use bounded controls. The shader cache
  separates those draws from the safe-math library. Prism's video kernels, general grades,
  floating-point input and encoder conversion keep Prism's compile options. Tests compare
  both ends of the exposure slider against the general path within one 8-bit code value.
- **Analysis.** Prism supplies waveform, parade and vectorscope analysis, target values and
  false-color bands. Kinema samples the picture, draws the traces and labels, and bins the
  histogram using Prism's Rec. 709 luma.
- **Delivery.** Prism supplies the Rec. 709 matrix, quantization range and export tags.
  Kinema packs the encoder's 4:2:0 planes with centered chroma. RGB output has full range and
  an identity matrix. **10-bit export still carries SDR.**

## Ownership and compatibility

Keep color science, transfer functions, grading primitives, keying, LUT interpretation and
scope definitions upstream in PrismColor. Changes here connect those APIs to editor controls,
the timeline and GPU scheduling. There is no selectable legacy engine.

Kinema still owns spatial operations such as edge feathering, sharpening and vignettes, and
the recipes for editor effects without an equivalent Prism operation. These include
Hue/Saturation/Lightness, channel mixing, vibrance, tonal adjustments, tint, film looks, color
replacement and luma keying. When Prism adds a corresponding operation, adopt it behind the
existing effect and parameter IDs. Keep numerical fixes to Prism operations in PrismColor.

There is no project format migration. Legacy color wheels, keys, hue curves, legal-range
controls and HDR conversion can change the appearance of a shot. Hue curves use perceptual
OKLCh and secondary qualifiers use HSL. Combined 1D shapers and 3D cubes are supported.
The inspector accepts up to 32 handles per curve. For older projects the renderer merges
coincident handles and samples longer curves down to the engine limit while retaining their
endpoints. The saved points remain intact. Keep a project copy and compare representative
frames before finishing a job started in an earlier build.

## Updating PrismColor

1. Review the upstream release's video behavior changes and notices. Change the exact version
   in the manifest, run `swift package resolve` and review the resolved revision and `NOTICE`.
2. Run the [build and test checks](../CONTRIBUTING.md). Include `PrismVideoTests`, the native
   grade comparison, scope tests and the media encode/decode tests on Apple silicon.
3. Check both appearance snapshots, a pre-existing project, and the two [reference
   benchmarks](../Benchmarks/README.md). Document intentional rendering differences.
4. Ship the manifest and lockfile together. Restore both and the matching notices for a rollback.
