// SPDX-License-Identifier: BSD-3-Clause
//
// SeedReconstructionFromRoughPoses adapts TriangulateAndRefineRoughPoses from
// colmap-metal (https://github.com/lanxinger/colmap-metal),
// ios/src/pose_refinement.cc, Copyright (c) 2026 Plinth, BSD-3-Clause.

#include "colmap/colmapkit/rough_pose_seed.h"

#include "colmap/estimators/bundle_adjustment_ceres.h"
#include "colmap/geometry/pose.h"
#include "colmap/math/math.h"
#include "colmap/sfm/incremental_mapper.h"
#include "colmap/sfm/incremental_triangulator.h"
#include "colmap/sfm/observation_manager.h"
#include "colmap/util/logging.h"

#include <algorithm>
#include <cmath>
#include <limits>
#include <stdexcept>

namespace colmap {
namespace internal {
namespace {

// Bundle adjustment ignores shorter tracks, so they do not support a camera.
constexpr size_t kMinTrackLength = 3;
constexpr size_t kMinSupportingPoints = 4;

// Relative change of observations below which refinement has converged.
constexpr double kMaxRefinementChange = 0.0005;

std::vector<frame_t> FindUnsupportedFrames(
    const Reconstruction& reconstruction) {
  std::vector<frame_t> unsupported;
  for (const frame_t frame_id : reconstruction.RegFrameIds()) {
    size_t num_supporting_points = 0;
    for (const data_t& data_id : reconstruction.Frame(frame_id).ImageIds()) {
      for (const Point2D& point2D :
           reconstruction.Image(data_id.id).Points2D()) {
        if (point2D.HasPoint3D() &&
            reconstruction.Point3D(point2D.point3D_id).track.Length() >=
                kMinTrackLength) {
          ++num_supporting_points;
        }
      }
    }
    if (num_supporting_points < kMinSupportingPoints) {
      unsupported.push_back(frame_id);
    }
  }
  return unsupported;
}

// Deregistering a frame shortens the tracks of its neighbors, which can leave
// those without support in turn.
void DeRegisterUnsupportedFrames(IncrementalMapper& mapper) {
  const Reconstruction& reconstruction = *mapper.Reconstruction();
  while (true) {
    const std::vector<frame_t> unsupported =
        FindUnsupportedFrames(reconstruction);
    if (unsupported.empty()) {
      return;
    }
    for (const frame_t frame_id : unsupported) {
      mapper.ObservationManager().DeRegisterFrame(frame_id);
    }
  }
}

void ThrowIfUnsupported(const Reconstruction& reconstruction) {
  if (reconstruction.NumRegImages() < 3 || reconstruction.NumPoints3D() == 0) {
    throw std::runtime_error(
        "The initial poses do not explain the matched features.");
  }
}

}  // namespace

std::shared_ptr<Reconstruction> SeedReconstructionFromRoughPoses(
    const std::shared_ptr<const DatabaseCache>& database_cache,
    const std::map<std::string, Rigid3d>& cam_from_world_by_name,
    const IncrementalPipelineOptions& pipeline_options,
    const RoughPoseSeedOptions& seed_options,
    const std::function<bool()>& check_if_stopped) {
  const auto is_stopped = [&check_if_stopped]() {
    return check_if_stopped && check_if_stopped();
  };

  auto reconstruction = std::make_shared<Reconstruction>();
  reconstruction->Load(*THROW_CHECK_NOTNULL(database_cache));

  std::vector<image_t> seeded_image_ids;
  double min_focal_length = std::numeric_limits<double>::infinity();
  for (const auto& [image_id, image] : reconstruction->Images()) {
    const auto pose = cam_from_world_by_name.find(image.Name());
    if (pose == cam_from_world_by_name.end()) {
      continue;
    }
    Frame& frame = reconstruction->Frame(image.FrameId());
    if (!frame.HasPose()) {
      frame.SetCamFromWorld(image.CameraId(), pose->second);
      reconstruction->RegisterFrame(image.FrameId());
    }
    seeded_image_ids.push_back(image_id);
    const Camera& camera = *image.CameraPtr();
    min_focal_length = std::min(
        {min_focal_length, camera.FocalLengthX(), camera.FocalLengthY()});
  }
  if (seeded_image_ids.size() < 3) {
    throw std::runtime_error(
        "Starting from initial poses needs at least three listed images with "
        "verified matches.");
  }
  // Triangulation depends on the order of the images. Hash map iteration does
  // not guarantee one.
  std::sort(seeded_image_ids.begin(), seeded_image_ids.end());

  IncrementalMapper mapper(database_cache);
  mapper.BeginReconstruction(reconstruction);

  IncrementalTriangulator::Options tri_options =
      pipeline_options.Triangulation();
  tri_options.complete_max_reproj_error = seed_options.initial_max_reproj_error;
  tri_options.merge_max_reproj_error = seed_options.initial_max_reproj_error;
  tri_options.min_angle = seed_options.min_tri_angle;
  const double initial_max_angle_error = RadToDeg(
      std::atan(seed_options.initial_max_reproj_error / min_focal_length));
  tri_options.create_max_angle_error =
      std::max(tri_options.create_max_angle_error, initial_max_angle_error);
  tri_options.continue_max_angle_error =
      std::max(tri_options.continue_max_angle_error, initial_max_angle_error);
  tri_options.re_max_angle_error =
      std::max({tri_options.re_max_angle_error,
                tri_options.create_max_angle_error,
                tri_options.continue_max_angle_error});

  for (const image_t image_id : seeded_image_ids) {
    if (is_stopped()) {
      mapper.EndReconstruction(/*discard=*/false);
      return reconstruction;
    }
    mapper.TriangulateImage(tri_options, image_id);
  }
  DeRegisterUnsupportedFrames(mapper);
  ThrowIfUnsupported(*reconstruction);

  IncrementalMapper::Options mapper_options = pipeline_options.Mapper();
  mapper_options.fix_existing_frames = false;
  mapper_options.filter_min_tri_angle = seed_options.min_tri_angle;

  BundleAdjustmentOptions ba_options =
      pipeline_options.GlobalBundleAdjustment();
  ba_options.check_if_stopped = check_if_stopped;
  ba_options.min_track_length = static_cast<int>(kMinTrackLength);
  // Wrong correspondences are common while the poses are rough.
  ba_options.ceres->loss_function_type = CeresLossFunctionType::HUBER;
  ba_options.ceres->loss_function_scale = 1.0;
  ba_options.ceres->solver_options.max_num_iterations =
      seed_options.max_num_iterations;
  ba_options.ceres->solver_options.function_tolerance = 1e-4;

  mapper.IterativeGlobalRefinement(seed_options.num_refinements,
                                   kMaxRefinementChange,
                                   mapper_options,
                                   ba_options,
                                   tri_options,
                                   /*normalize_reconstruction=*/false);
  if (!is_stopped()) {
    mapper.ObservationManager().FilterObservationsWithNegativeDepth();
    DeRegisterUnsupportedFrames(mapper);
    ThrowIfUnsupported(*reconstruction);
  }
  mapper.EndReconstruction(/*discard=*/false);
  return reconstruction;
}

bool AlignReconstructionToRoughPoses(
    const std::map<std::string, Rigid3d>& cam_from_world_by_name,
    Reconstruction& reconstruction) {
  std::vector<Eigen::Quaterniond> rough_from_refined;
  std::vector<Eigen::Vector3d> refined_centers;
  std::vector<Eigen::Vector3d> rough_centers;
  Eigen::Vector3d refined_mean = Eigen::Vector3d::Zero();
  Eigen::Vector3d rough_mean = Eigen::Vector3d::Zero();
  for (const image_t image_id : reconstruction.RegImageIds()) {
    const Image& image = reconstruction.Image(image_id);
    const auto pose = cam_from_world_by_name.find(image.Name());
    if (pose == cam_from_world_by_name.end()) {
      continue;
    }
    const Rigid3d refined_cam_from_world = image.CamFromWorld();
    rough_from_refined.push_back(pose->second.rotation().inverse() *
                                 refined_cam_from_world.rotation());
    refined_centers.push_back(refined_cam_from_world.TgtOriginInSrc());
    rough_centers.push_back(pose->second.TgtOriginInSrc());
    refined_mean += refined_centers.back();
    rough_mean += rough_centers.back();
  }
  if (rough_centers.size() < 2) {
    return false;
  }
  refined_mean /= static_cast<double>(refined_centers.size());
  rough_mean /= static_cast<double>(rough_centers.size());

  double refined_spread = 0;
  double rough_spread = 0;
  for (size_t i = 0; i < rough_centers.size(); ++i) {
    refined_spread += (refined_centers[i] - refined_mean).squaredNorm();
    rough_spread += (rough_centers[i] - rough_mean).squaredNorm();
  }
  const double scale = std::sqrt(rough_spread / refined_spread);
  if (!std::isfinite(scale) || scale <= 0) {
    return false;
  }
  const Eigen::Quaterniond rotation = AverageQuaternions(
      rough_from_refined, std::vector<double>(rough_from_refined.size(), 1.0));
  reconstruction.Transform(
      Sim3d(scale, rotation, rough_mean - scale * (rotation * refined_mean)));
  return true;
}

}  // namespace internal
}  // namespace colmap
