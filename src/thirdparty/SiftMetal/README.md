# SiftMetal Third-Party Import

This directory contains a narrow Objective-C++/Metal SIFT extractor import
originally derived from the byplay COLMAP Metal fork (`bf01a458b958fbe31fcb67643c44e873e6ec2dd0`)
and updated with the Nov 30, 2026 extractor accuracy and performance overhaul
from `lanxinger/colmap-metal`:

```text
lanxinger/colmap-metal
fa505557 (incorporating 6d7b2b2b + 7d248d9d + ab3489a7)
```

The prior-art forks describe the implementation as a port of Luke Van In's
SIFTMetal Swift library, adapted for COLMAP integration. The upstream SIFTMetal
license is MIT; the license text is included in `LICENSE`. `cmake/EmbedBinary.cmake`
is BSD-3-Clause.

## Contents

- `SiftMetal.h` exposes a small C++ API around grayscale `uint8_t` input,
  SIFT keypoints, float descriptors, and structured status reporting.
- `SiftMetal.mm` owns the Metal device, pipelines, aspect-aware lazy pyramid
  textures, and cross-octave batched extraction flow.
- `include/*.h` contains shared structs used by both Objective-C++ and Metal.
- `shaders/*.metal` and `shaders/Common.hpp` contain the `-fno-fast-math`
  compute kernels (simdgroup-cooperative descriptors, on-the-fly gradients).
- `CMakeLists.txt` compiles `sift.metallib` offline and embeds it into
  `colmap_sift_metal` via `cmake/EmbedBinary.cmake` (`sift_metal_library_data.cc`).

## Integration Notes

The parent build includes this subtree only when `SIFT_METAL_ENABLED` resolves
true. The runtime loader instantiates the `MTLLibrary` directly from the
embedded byte array (`dispatch_data_create` + `newLibraryWithData:error:`) so
no sidecar `sift.metallib` file is required in macOS/iOS XCFrameworks or CLI
binaries. An explicit `COLMAP_SIFT_METAL_METALLIB` or
`COLMAP_SIFT_METAL_METALLIB_PATH` environment variable still overrides the
embedded library for local shader development.

The implementation is intentionally not wired as a default extractor by this
subtree. COLMAP integration lives in `src/colmap/feature/sift.cc` and remains
behind the explicit `SiftExtraction.use_metal` option. `FrameFeatureExtractionV1`
remains strictly CPU-only for artifact determinism.

## Provenance Caveat

SIFTMetal's upstream README says it was based on IPOL SIFT and OpenSIFT. Before
an upstream COLMAP pull request, re-check whether those notices must also be
included because of derivative implementation details, not merely algorithmic
inspiration.
