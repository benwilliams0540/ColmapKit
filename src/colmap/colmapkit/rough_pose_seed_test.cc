// SPDX-License-Identifier: BSD-3-Clause

#include "colmap/colmapkit/rough_pose_seed.h"

#include "colmap/geometry/pose.h"
#include "colmap/math/math.h"
#include "colmap/math/random_eigen.h"
#include "colmap/scene/database.h"
#include "colmap/scene/synthetic.h"
#include "colmap/util/testing.h"

#include <stdexcept>

#include <gtest/gtest.h>

namespace colmap {
namespace internal {
namespace {

using PosesByName = std::map<std::string, Rigid3d>;

struct Scene {
  Reconstruction truth;
  std::shared_ptr<DatabaseCache> cache;
  PosesByName true_poses;
};

Scene MakeScene(const int num_images) {
  SetPRNGSeed(0);
  SyntheticDatasetOptions options;
  options.num_rigs = 1;
  options.num_cameras_per_rig = 1;
  options.num_frames_per_rig = num_images;
  options.num_points3D = 200;
  Scene scene;
  auto database = Database::Open(CreateTestDir() / "database.db");
  SynthesizeDataset(options, &scene.truth, database.get());
  scene.cache = DatabaseCache::Create(*database, DatabaseCache::Options());
  for (const auto& [image_id, image] : scene.truth.Images()) {
    scene.true_poses.emplace(image.Name(), image.CamFromWorld());
  }
  return scene;
}

double SceneSize(const PosesByName& poses) {
  double size = 0;
  for (const auto& [name1, pose1] : poses) {
    for (const auto& [name2, pose2] : poses) {
      size = std::max(size,
                      (pose1.TgtOriginInSrc() - pose2.TgtOriginInSrc()).norm());
    }
  }
  return size;
}

PosesByName Perturb(const PosesByName& poses,
                    const double rotation_degrees,
                    const double translation) {
  PosesByName rough;
  for (const auto& [name, cam_from_world] : poses) {
    const Eigen::Vector3d axis = RandomEigenVectord<3>().normalized();
    Rigid3d world_from_cam = Inverse(cam_from_world);
    world_from_cam.rotation() =
        Eigen::AngleAxisd(DegToRad(rotation_degrees), axis) *
        world_from_cam.rotation();
    world_from_cam.translation() +=
        translation * RandomEigenVectord<3>().normalized();
    rough.emplace(name, Inverse(world_from_cam));
  }
  return rough;
}

void ExpectPosesNear(const Reconstruction& reconstruction,
                     const PosesByName& poses,
                     const double max_rotation_degrees,
                     const double max_translation) {
  for (const image_t image_id : reconstruction.RegImageIds()) {
    const Image& image = reconstruction.Image(image_id);
    const Rigid3d& expected = poses.at(image.Name());
    EXPECT_LT(RadToDeg(image.CamFromWorld().rotation().angularDistance(
                  expected.rotation())),
              max_rotation_degrees)
        << image.Name();
    EXPECT_LT(
        (image.CamFromWorld().TgtOriginInSrc() - expected.TgtOriginInSrc())
            .norm(),
        max_translation)
        << image.Name();
  }
}

TEST(SeedReconstructionFromRoughPoses, RefinesRoughPoses) {
  const Scene scene = MakeScene(8);
  const double size = SceneSize(scene.true_poses);
  const PosesByName rough =
      Perturb(scene.true_poses, /*rotation_degrees=*/0.5, 0.01 * size);

  const auto seed =
      SeedReconstructionFromRoughPoses(scene.cache,
                                       rough,
                                       IncrementalPipelineOptions(),
                                       RoughPoseSeedOptions(),
                                       /*check_if_stopped=*/{});

  EXPECT_EQ(seed->NumRegImages(), 8);
  EXPECT_GT(seed->NumPoints3D(), 180);
  EXPECT_LT(seed->ComputeMeanReprojectionError(), 0.1);
  // The free gauge can move by about the error of the supplied poses.
  EXPECT_TRUE(AlignReconstructionToRoughPoses(scene.true_poses, *seed));
  ExpectPosesNear(*seed, scene.true_poses, 0.05, 0.001 * size);
}

TEST(SeedReconstructionFromRoughPoses, LeavesUnlistedImagesForThePipeline) {
  const Scene scene = MakeScene(8);
  PosesByName listed = scene.true_poses;
  const std::string unlisted = listed.begin()->first;
  listed.erase(unlisted);
  listed.emplace("not-in-the-database.jpg", Rigid3d());

  const auto seed =
      SeedReconstructionFromRoughPoses(scene.cache,
                                       listed,
                                       IncrementalPipelineOptions(),
                                       RoughPoseSeedOptions(),
                                       /*check_if_stopped=*/{});

  EXPECT_EQ(seed->NumRegImages(), 7);
  // Ending a reconstruction drops its unregistered images. The pipeline loads
  // them again from the cache.
  EXPECT_EQ(seed->FindImageWithName(unlisted), nullptr);
}

TEST(SeedReconstructionFromRoughPoses, RejectsUnusablePoses) {
  const Scene scene = MakeScene(8);
  const auto seed = [&](const PosesByName& poses) {
    return SeedReconstructionFromRoughPoses(scene.cache,
                                            poses,
                                            IncrementalPipelineOptions(),
                                            RoughPoseSeedOptions(),
                                            /*check_if_stopped=*/{});
  };
  PosesByName two = scene.true_poses;
  two.erase(std::next(two.begin(), 2), two.end());
  EXPECT_THROW(seed(two), std::runtime_error);

  PosesByName same_place;
  for (const auto& [name, pose] : scene.true_poses) {
    same_place.emplace(name, Rigid3d());
  }
  EXPECT_THROW(seed(same_place), std::runtime_error);
}

TEST(SeedReconstructionFromRoughPoses, StopsWhenAsked) {
  const Scene scene = MakeScene(8);
  const auto seed =
      SeedReconstructionFromRoughPoses(scene.cache,
                                       scene.true_poses,
                                       IncrementalPipelineOptions(),
                                       RoughPoseSeedOptions(),
                                       [] { return true; });
  EXPECT_EQ(seed->NumPoints3D(), 0);
}

TEST(AlignReconstructionToRoughPoses, UndoesASimilarity) {
  Scene scene = MakeScene(6);
  scene.truth.Transform(Sim3d(0.3,
                              Eigen::Quaterniond(Eigen::AngleAxisd(
                                  1.1, Eigen::Vector3d(1, 2, 3).normalized())),
                              Eigen::Vector3d(4, 5, 6)));
  ASSERT_TRUE(AlignReconstructionToRoughPoses(scene.true_poses, scene.truth));
  ExpectPosesNear(scene.truth, scene.true_poses, 1e-3, 1e-6);
}

TEST(AlignReconstructionToRoughPoses, HandlesCamerasOnALine) {
  Scene scene = MakeScene(6);
  PosesByName line;
  for (const auto& [name, pose] : scene.true_poses) {
    line.emplace(name,
                 Rigid3d(Eigen::Quaterniond::Identity(),
                         Eigen::Vector3d(double(line.size()), 0, 0)));
  }
  for (const image_t image_id : scene.truth.RegImageIds()) {
    const Image& image = scene.truth.Image(image_id);
    scene.truth.Frame(image.FrameId())
        .SetCamFromWorld(image.CameraId(), line.at(image.Name()));
  }
  // Rotating about the line leaves every camera center in place, so only the
  // camera orientations can undo it.
  scene.truth.Transform(Sim3d(
      2.0,
      Eigen::Quaterniond(Eigen::AngleAxisd(0.8, Eigen::Vector3d::UnitX())),
      Eigen::Vector3d(0, 1, 0)));
  ASSERT_TRUE(AlignReconstructionToRoughPoses(line, scene.truth));
  ExpectPosesNear(scene.truth, line, 1e-3, 1e-6);
}

}  // namespace
}  // namespace internal
}  // namespace colmap
