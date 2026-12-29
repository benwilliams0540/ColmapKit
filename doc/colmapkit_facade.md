# ColmapKit Facade Notes

Date: 2026-12-28

`ColmapKit` is the first native-library seam for embedding COLMAP sparse
reconstruction in Apple apps such as Splats. It is intentionally a narrow C ABI
instead of a Swift-facing C++ API.

For this evidence slice, the authoritative Metal/runtime status is in
[colmapkit_metal_runtime.md](colmapkit_metal_runtime.md). Splats on macOS uses
Metal SIFT extraction with CPU matching. Affine shape estimation and domain size
pooling run on the CPU extractor.

## Implemented Surface

Header:

```text
src/colmap/colmapkit/colmapkit.h
```

Library target:

```text
colmap_colmapkit
```

Link-validation sample:

```text
colmapkit_sparse_reconstruct
```

The sparse reconstruction operation is:

```c
ColmapKitStatus ColmapKitRunSparseReconstruction(
    const ColmapKitSparseReconstructionConfig* config,
    ColmapKitSparseReconstructionResult* result);
```

It runs:

1. SIFT feature extraction.
2. Sequential, exhaustive, spatial, or imported-pair matching.
3. Incremental mapping through `RunIncrementalMapperImpl`, or from approximate
   camera poses (see below).
4. Optional sparse text export alongside COLMAP's sparse binary output.

The result reports model count, largest model index, registered image count,
sparse point count, observation count, mean reprojection error, and a fixed-size
status message.

Progress uses the existing callback ABI and stages:

- preparing
- feature extraction
- matching
- mapping
- sparse text export
- finished
- failed
- cancelled

`ColmapKitProgressEvent` is unchanged from the v0.2.0 ABI. Feature extraction
reports images processed against the known image total and includes the most
recent image name in `detail`. Every matcher reports image pairs processed
against an exact pair total. Mapping reports the number of unique registered
images across retained models against the mapper input image count.

Each long stage emits an explicit `0 / total` start event and a final event.
Intermediate extraction and matching state is collected by their controller
threads, then emitted by the reconstruction thread at most four times per
second. Mapping registration events use the same rate limit. Counts are
monotonic within a stage and reset when the next stage begins. All public
callback invocations remain on the reconstruction thread; the callback makes no
UI-thread assumption.

The callback message pointers are valid only during the callback invocation.
Callers that need to keep messages must copy them.

### Pairing, position, and pose inputs (ABI version 3)

The fields after `evidence_path` in `ColmapKitSparseReconstructionConfig` are
append-only. A caller compiled against version 2 passes `struct_size == 168` and
behaves as before; `sparse_reconstruction_abi_version` in the result says which
version ran. Only the exact released sizes are accepted.

| Field | File format | Effect |
| --- | --- | --- |
| `match_list_path` | `IMAGE_NAME1 IMAGE_NAME2` | With `COLMAPKIT_MATCHER_IMPORTED_PAIRS`, only these pairs are matched. |
| `single_camera_per_folder` | | Images in the same sub-folder share one camera. Excludes `single_camera`. |
| `position_prior_path` | `IMAGE_NAME LAT LON ALT` | WGS84 positions, stored as pose priors before matching. `COLMAPKIT_MATCHER_SPATIAL` pairs images by them. |
| `initial_pose_path` | `IMAGE_NAME QW QX QY QZ TX TY TZ` | Approximate camera-from-world poses to start mapping from. |
| `snapshot_path`, `snapshot_frames_freq` | | Writes the model placed so far during mapping. |

Files are UTF-8 with one entry per line. Blank lines and `#` comments are
skipped. Image names are relative to `image_path` and cannot contain spaces. A
line that does not parse is an `INVALID_ARGUMENT` that names the line. Pairs
that name an unknown image are skipped, and a list without any known pair fails
before matching.

Position priors only choose pairs. They do not constrain bundle adjustment and
do not georeference the result.

Initial poses do not need to cover every image: at least three must be listed,
and the other images are registered incrementally afterwards. The listed cameras
are triangulated from the verified matches, refined, and handed to the
incremental pipeline. The result is then aligned back to the listed poses, so it
keeps the caller's world frame and scale. Poses from a phone's motion tracking
or from an earlier reconstruction are typical sources. They make the frame
predictable; they do not make mapping noticeably faster.

Snapshots are complete binary models in sub-folders whose names sort by time.
The facade never deletes them. The progress callback runs on the thread that
writes them, so it can safely delete older ones.

The result adds `verified_image_pairs`, `imported_position_priors`, and
`seeded_images`. The same numbers are in the evidence JSON.

### Sparse-model post-processing

The synchronous sparse-model post-processing surface is:

```c
ColmapKitStatus ColmapKitRunPointFiltering(
    const ColmapKitPointFilteringConfig* config,
    ColmapKitPointFilteringResult* result);

ColmapKitStatus ColmapKitRunModelCropping(
    const ColmapKitModelCroppingConfig* config,
    ColmapKitModelCroppingResult* result);

ColmapKitStatus ColmapKitRunModelConversion(
    const ColmapKitModelConversionConfig* config,
    ColmapKitModelConversionResult* result);
```

The entry points are short, blocking operations. They do not create job handles,
threads, or cancellation state.

`ColmapKitRunPointFiltering` matches `colmap point_filtering` by applying the
same operations in the same order:

1. `ObservationManager::FilterAllPoints3D(max_reproj_error, min_tri_angle)`.
2. `ObservationManager::FilterPoints3DWithShortTracks(min_track_len)`.

`ColmapKitRunModelCropping` matches the six-coordinate
`colmap model_cropper --boundary x1,y1,z1,x2,y2,z2` path. The C ABI deliberately
uses typed `min_x`, `min_y`, `min_z`, `max_x`, `max_y`, and `max_z` fields
instead of re-parsing the comma-separated boundary string currently assembled
by Splats. It writes the cropped binary model plus the CLI-compatible
`bbox_aligned.txt` and `bbox_oriented.txt` files. The CLI's percentile boundary
form and GPS-transform form are not exposed.

`ColmapKitRunModelConversion` matches `colmap model_converter` for `TXT` output.
It also supports `BIN` output because the reverse conversion is the same
read/write path. Other converter formats remain outside the narrow facade.

Every new config and result has `struct_size` as its first field. Results include
the status, input/output point counts, input/output registered-image counts,
operation-specific counters, and a fixed-capacity
`message[COLMAPKIT_MESSAGE_CAPACITY]`. Paths remain UTF-8 C strings. The facade
validates required paths, complete sparse-model inputs, filter values, crop
bounds, and conversion type before entering the COLMAP operation.

## Intentional Non-Surface

The facade does not expose:

- raw COLMAP C++ objects
- `OptionManager` or CLI argument parsing
- Qt, OpenGL, SiftGPU, GUI, MVS, pycolmap, or ONNX surfaces
- direct database mutation APIs
- bundle adjustment tuning beyond a small set of sparse defaults
- GPS or percentile crop boundaries
- NVM, Bundler, VRML, PLY, R3D, or CAM conversion
- ownership of process-global logging policy beyond optional
  `ColmapKitInitialize`

This keeps the Swift boundary small enough for an XCFramework and leaves room to
change internal COLMAP calls without breaking Splats.

## Current Build Evidence

Validated target build:

```bash
cmake --build build-codex-metal --target colmapkit_sparse_reconstruct
```

Validated sample help path:

```bash
build-codex-metal/src/colmap/colmapkit/colmapkit_sparse_reconstruct --help
```

Validated error path:

```bash
build-codex-metal/src/colmap/colmapkit/colmapkit_sparse_reconstruct \
  --database_path /private/tmp/colmapkit-smoke/database.db \
  --image_path /path/that/does/not/exist \
  --output_path /private/tmp/colmapkit-smoke/sparse
```

Result:

```text
image_path must be an existing directory.
```

Validated CLI-vs-ColmapKit fixture comparison:

```bash
python3 scripts/python/colmapkit_compare.py \
  --colmap-bin build-codex-metal/src/colmap/exe/colmap \
  --colmapkit-bin \
    build-codex-metal/src/colmap/colmapkit/colmapkit_sparse_reconstruct \
  --run-dir /private/tmp/colmapkit-compare-run \
  --generate-synthetic-fixture \
  --force
```

Result:

```text
Comparison passed.
```

The generated 8-image synthetic fixture produced exact CPU parity for the compared
database and sparse model metrics:

- images: 8
- keypoints/descriptors: 54130
- verified pairs: 17
- verified inliers: 3615
- sparse models: 1
- registered images: 8
- sparse points: 612
- observations: 2453
- mean reprojection error: 0.3380671744135806

### Progress emission

The progress path is covered by the controller tests and the C ABI test:

```bash
ctest --test-dir build-colmapkit-apple-sceneprep/macos/macos-arm64 \
  --output-on-failure \
  -R '^(controllers/(feature_extraction_test|feature_matching_test)|colmapkit/sparse_reconstruction_progress_test)$'
```

The tests verify exact image and pair counts, known exhaustive totals,
sequential and spatial block accounting, monotonic counts, stage resets,
same-thread synchronous callbacks, and cancellation during active feature
extraction.

A deterministic 120-image, 1024 x 768 PGM fixture was also reconstructed with
CPU SIFT, CPU sequential matching at overlap 10, one thread, and mapper seed
zero. The before run used the published v0.2.0 XCFramework; the after run used
this implementation. Both completed with two models, 120 registered images,
6,587 sparse points, 198,826 observations, and mean reprojection error
0.472081. Their binary and text sparse-model directories are byte-identical,
and their SQLite logical dumps have the same SHA-256.

The saved event streams are:

```text
dist/colmapkit-progress-v0.2.1/tests/progress-before-v0.2.0.log
dist/colmapkit-progress-v0.2.1/tests/progress-after.log
```

Measured callback gaps:

```text
published v0.2.0 overall maximum: 106.691 seconds
new overall maximum:              15.589 seconds
new feature-extraction maximum:    0.972 seconds
new matching maximum:              0.859 seconds
```

The remaining overall maximum is mapper work between registration callbacks;
it is not an extraction or matching emission gap. The after stream contains
121 extraction events ending at 120/120, 118 matching events ending at
713/713, and 67 mapping events ending at 120/120. A mechanical audit confirms
monotonic `current`, stable `total`, and a zero reset at each long-stage
boundary.

### Post-processing parity

Validated fixture parity:

```bash
cmake --build build-mise-metal-tests \
  --target colmap_colmapkit_model_postprocessing_test
ctest --test-dir build-mise-metal-tests \
  -R '^colmapkit/model_postprocessing_test$' \
  --output-on-failure
```

Result on 2026-07-27:

```text
1/1 Test #136: colmapkit/model_postprocessing_test ... Passed
100% tests passed, 0 tests failed out of 1
```

The test executable contains five fixture tests. It builds a deterministic
binary sparse model with one rig, four registered frames, twelve points, one
short track, and one deliberately high-error observation. It invokes the real
CLI command implementations and the C ABI on the same input, then verifies:

- `point_filtering`: identical retained point identifiers, coordinates, and
  track lengths.
- `model_cropper`: identical retained points and byte-identical
  `bbox_aligned.txt` / `bbox_oriented.txt`.
- `model_converter --output_type TXT`: byte-identical `rigs`, `cameras`,
  `frames`, `images`, and `points3D` text files.
- The free reverse `TXT` to `BIN` path: byte-identical binary model files.
- Invalid paths, inverted bounds, and unsupported conversion types return a
  status plus a human-readable message.

### Apple framework compile, symbol, and runtime evidence

The combined Apple package records its exact source commit in
`dist/colmapkit-apple-sceneprep/artifact-summary.txt` and is rebuilt with:

```bash
COLMAPKIT_VCPKG_ROOT=/private/tmp/colmap-vcpkg-sceneprep-20260727 \
X_VCPKG_REGISTRIES_CACHE="$HOME/.cache/vcpkg/registries" \
VCPKG_DEFAULT_BINARY_CACHE="$HOME/.cache/vcpkg/archives" \
bash scripts/build_colmapkit_apple_xcframework.sh
```

The resulting XCFramework contains exactly:

```text
macos-arm64             platform MACOS         minOS 15.0
ios-arm64               platform IOS           minOS 18.0
ios-arm64-simulator     platform IOSSIMULATOR  minOS 18.0
```

Every slice exports the existing reconstruction ABI plus the Scene Prep
operations:

```text
_ColmapKitRunSparseReconstruction
_ColmapKitRunPointFiltering
_ColmapKitRunModelCropping
_ColmapKitRunModelConversion
```

The packager also verifies that all three public headers and module maps are
byte-identical, every header declares the four entry points, the module maps
expose `colmapkit.h`, and Swift imports and links all four operations for macOS,
generic iPhoneOS, and iPhoneSimulator.

The deterministic iOS Simulator harness runs the same packaged Simulator slice
in-process. Its eight-image fixture produced 603 sparse points, retained 603
readable points after permissive filtering, cropped the model to a readable
303-point bounded subset, wrote all five TXT model files, left the binary input
model byte-identical, and returned `COLMAPKIT_STATUS_INVALID_ARGUMENT` plus
`input_path must be an existing directory.` for a missing model. Cancellation
also returned `COLMAPKIT_STATUS_CANCELLED`.

The physical M1 iPad proof reached compile, developer signing, installation,
and cleanup. Launch was denied because the device was locked, so physical
execution of these operations remains unverified.

## Packaging Evidence and Remaining Blockers

The current blocker matrix is maintained in:

```text
doc/colmapkit_packaging_blockers.md
```

The macOS arm64 package is self-contained for the current Splats target policy.
The dependency closure is built with the checked-in vcpkg triplet
`cmake/vcpkg-triplets/arm64-osx-release-macos15.cmake`, and OpenMP is supplied by
`scripts/build_libomp_macos.sh` instead of the Homebrew `libomp` bottle.

Current `otool -L` evidence shows only system frameworks/libraries plus the
vendored runtime:

```text
@loader_path/Frameworks/libomp.dylib
```

Current deployment evidence:

```text
ColmapKit minOS: 15.0
Vendored libomp.dylib minOS: 15.0
Deployment mismatches: 0
```

Current signing verification:

```text
dist/colmapkit/ColmapKit.xcframework: valid on disk
dist/colmapkit/ColmapKit.xcframework: satisfies its Designated Requirement
```

## iOS Probe Evidence

Validated build and package command:

```bash
COLMAPKIT_IOS_BUILD=ON \
COLMAPKIT_IOS_USE_VCPKG=ON \
COLMAPKIT_IOS_FAIL_ON_BLOCKER=ON \
COLMAPKIT_VCPKG_ROOT=/private/tmp/colmap-vcpkg \
COLMAPKIT_VCPKG_INSTALLED_DIR=/private/tmp/colmap-vcpkg-installed-ios-framework \
bash scripts/probe_colmapkit_ios.sh
```

This writes:

```text
dist/colmapkit-ios-probe/summary.md
dist/colmapkit-ios-probe/ios-arm64-configure.log
dist/colmapkit-ios-probe/ios-arm64-build.log
dist/colmapkit-ios-probe/ios-simulator-arm64-configure.log
dist/colmapkit-ios-probe/ios-simulator-arm64-build.log
dist/colmapkit-ios/ColmapKit.xcframework
dist/colmapkit-ios/framework-audit.txt
dist/colmapkit-ios/xcframework-info.txt
dist/colmapkit-ios/smoke/colmapkit-smoke
```

The probe intentionally defaults to strict dependency mode, which ignores local
macOS package prefixes such as `/opt/homebrew`, `/usr/local`, and
`/opt/anaconda3`. This prevents a false-positive iOS configure that accidentally
links host macOS libraries.

Current result:

- arm64 iPhoneOS slice: configure, compile, and link pass.
- arm64 iPhoneSimulator slice: configure, compile, and link pass.
- the XCFramework contains exactly those two slices with minOS 18.0.
- both Mach-O dependency audits reject host/macOS-only paths and frameworks.
- a generated arm64 Simulator Swift program imports the module, references
  sparse reconstruction plus filtering, cropping, and conversion, and links
  successfully against the XCFramework.

This proves framework build form, module import, and link closure. The packaged
Simulator slice also passes the deterministic reconstruction, post-processing,
invalid-input, input-immutability, and cancellation runtime harness described
above. Physical-device execution, representative production workload behavior,
and no-fallback Metal execution remain separate runtime gates.
