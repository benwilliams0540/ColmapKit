// SPDX-License-Identifier: BSD-3-Clause

#pragma once

#include "colmap/controllers/incremental_pipeline.h"
#include "colmap/geometry/rigid3.h"
#include "colmap/scene/database_cache.h"
#include "colmap/scene/reconstruction.h"

#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

namespace colmap {
namespace internal {

struct RoughPoseSeedOptions {
  // Reprojection error accepted while the supplied poses are still rough, in
  // pixels at the resolution of the stored keypoints.
  double initial_max_reproj_error = 15.0;
  // Minimum triangulation angle in degrees.
  double min_tri_angle = 1.0;
  // Rounds of bundle adjustment, track completion and outlier filtering.
  int num_refinements = 2;
  int max_num_iterations = 50;
};

// Builds a model that the incremental pipeline can continue from. Registers
// every image named in `cam_from_world_by_name` with its supplied pose,
// triangulates with a tolerance that suits rough poses, and refines poses,
// intrinsics and points together. Images without enough support are left
// unregistered, so that the pipeline can try them again. The model stays in the
// world frame of the supplied poses.
//
// Throws if fewer than three of the named images have verified matches or if
// the poses do not explain them. Stops early when `check_if_stopped` returns
// true, in which case the caller must discard the result.
std::shared_ptr<Reconstruction> SeedReconstructionFromRoughPoses(
    const std::shared_ptr<const DatabaseCache>& database_cache,
    const std::map<std::string, Rigid3d>& cam_from_world_by_name,
    const IncrementalPipelineOptions& pipeline_options,
    const RoughPoseSeedOptions& seed_options,
    const std::function<bool()>& check_if_stopped);

// Moves the reconstruction into the world frame and scale of the supplied
// poses. The incremental pipeline normalizes models while it refines them,
// which discards both. The rotation comes from the camera orientations, so a
// camera path along a straight line is well defined too. Returns false and
// leaves the model unchanged if fewer than two named images are registered or
// if they share one position.
bool AlignReconstructionToRoughPoses(
    const std::map<std::string, Rigid3d>& cam_from_world_by_name,
    Reconstruction& reconstruction);

}  // namespace internal
}  // namespace colmap
