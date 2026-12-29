// SPDX-License-Identifier: BSD-3-Clause

#include "colmap/colmapkit/colmapkit.h"
#include "colmap/geometry/gps.h"
#include "colmap/geometry/pose.h"
#include "colmap/math/math.h"
#include "colmap/math/random_eigen.h"
#include "colmap/scene/database.h"
#include "colmap/scene/reconstruction.h"
#include "colmap/scene/synthetic.h"
#include "colmap/sensor/bitmap.h"
#include "colmap/util/file.h"
#include "colmap/util/testing.h"

#include <algorithm>
#include <cstddef>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include <gtest/gtest.h>

namespace colmap {
namespace {

constexpr size_t kV2ConfigSize =
    offsetof(ColmapKitSparseReconstructionConfig, match_list_path);
constexpr size_t kV2ResultSize =
    offsetof(ColmapKitSparseReconstructionResult, verified_image_pairs);

// A database with features but without matches, plus blank images of the same
// names, so that a run starts at matching.
class SparseReconstructionInputsTest : public ::testing::Test {
 protected:
  static constexpr int kNumImages = 8;

  void SetUp() override {
    SetPRNGSeed(0);
    directory_ = CreateTestDir();
    database_path_ = (directory_ / "database.db").string();
    image_path_ = (directory_ / "images").string();
    output_path_ = (directory_ / "sparse").string();
    CreateDirIfNotExists(image_path_);

    SyntheticDatasetOptions options;
    options.num_rigs = 1;
    options.num_cameras_per_rig = 1;
    options.num_frames_per_rig = kNumImages;
    options.num_points3D = 200;
    options.camera_has_prior_focal_length = true;
    auto database = Database::Open(database_path_);
    SynthesizeDataset(options, &truth_, database.get());
    database->ClearMatches();
    database->ClearTwoViewGeometries();

    Bitmap bitmap(1024, 768, /*as_rgb=*/true);
    bitmap.Fill(BitmapColor<uint8_t>(200, 100, 50));
    for (const Image& image : database->ReadAllImages()) {
      names_.push_back(image.Name());
      ASSERT_TRUE(
          bitmap.Write(std::filesystem::path(image_path_) / image.Name()));
    }
    std::sort(names_.begin(), names_.end());

    config_.struct_size = sizeof(config_);
    config_.database_path = database_path_.c_str();
    config_.image_path = image_path_.c_str();
    config_.output_path = output_path_.c_str();
    config_.single_camera = 1;
    config_.max_image_size = -1;
    config_.num_threads = 2;
    config_.mapper_min_model_size = 3;
    config_.matcher = COLMAPKIT_MATCHER_EXHAUSTIVE;
    result_.struct_size = sizeof(result_);
  }

  std::string WriteText(const std::string& name, const std::string& text) {
    const auto path = directory_ / name;
    std::ofstream(path) << text;
    return path.string();
  }

  // Listed cameras with an offset, in the format of initial_pose_path.
  std::string PoseLines(const size_t num_images,
                        const double offset,
                        const Sim3d& listed_from_truth) {
    std::ostringstream lines;
    lines << std::setprecision(17);
    for (size_t i = 0; i < num_images; ++i) {
      Rigid3d world_from_cam = Inverse(TransformCameraWorld(
          listed_from_truth,
          truth_.FindImageWithName(names_[i])->CamFromWorld()));
      world_from_cam.translation() +=
          offset * RandomEigenVectord<3>().normalized();
      const Rigid3d cam_from_world = Inverse(world_from_cam);
      const Eigen::Quaterniond& q = cam_from_world.rotation();
      const Eigen::Vector3d& t = cam_from_world.translation();
      lines << names_[i] << ' ' << q.w() << ' ' << q.x() << ' ' << q.y() << ' '
            << q.z() << ' ' << t.x() << ' ' << t.y() << ' ' << t.z() << '\n';
    }
    return lines.str();
  }

  std::set<std::pair<std::string, std::string>> VerifiedPairs() const {
    const auto database = Database::Open(database_path_);
    std::set<std::pair<std::string, std::string>> pairs;
    for (const auto& [pair_id, geometry] : database->ReadTwoViewGeometries()) {
      if (geometry.inlier_matches.empty()) {
        continue;
      }
      const auto [image_id1, image_id2] = PairIdToImagePair(pair_id);
      std::string name1 = database->ReadImage(image_id1).Name();
      std::string name2 = database->ReadImage(image_id2).Name();
      if (name2 < name1) {
        std::swap(name1, name2);
      }
      pairs.emplace(std::move(name1), std::move(name2));
    }
    return pairs;
  }

  ColmapKitStatus Run() {
    return ColmapKitRunSparseReconstruction(&config_, &result_);
  }

  void ExpectInvalid(const std::string& message) {
    EXPECT_EQ(Run(), COLMAPKIT_STATUS_INVALID_ARGUMENT);
    EXPECT_NE(std::string(result_.message).find(message), std::string::npos)
        << result_.message;
    result_ = {};
    result_.struct_size = sizeof(result_);
  }

  std::filesystem::path directory_;
  std::string database_path_;
  std::string image_path_;
  std::string output_path_;
  Reconstruction truth_;
  std::vector<std::string> names_;
  ColmapKitSparseReconstructionConfig config_ = {};
  ColmapKitSparseReconstructionResult result_ = {};
};

TEST_F(SparseReconstructionInputsTest, KeepsReleasedVersion2Layout) {
  EXPECT_EQ(kV2ConfigSize, 168u);
  EXPECT_EQ(kV2ResultSize, 1376u);

  // A version 2 caller allocates only the version 2 bytes. The bytes after them
  // belong to someone else and must be neither read nor written.
  std::vector<char> config(sizeof(config_), '\x5a');
  config_.struct_size = kV2ConfigSize;
  std::memcpy(config.data(), &config_, kV2ConfigSize);
  std::vector<char> result(sizeof(result_), '\x5a');
  const size_t result_size = kV2ResultSize;
  std::memcpy(result.data(), &result_size, sizeof(result_size));

  ASSERT_EQ(ColmapKitRunSparseReconstruction(
                reinterpret_cast<const ColmapKitSparseReconstructionConfig*>(
                    config.data()),
                reinterpret_cast<ColmapKitSparseReconstructionResult*>(
                    result.data())),
            COLMAPKIT_STATUS_OK);
  EXPECT_TRUE(std::all_of(result.begin() + kV2ResultSize,
                          result.end(),
                          [](const char byte) { return byte == '\x5a'; }));
  std::memcpy(&result_, result.data(), kV2ResultSize);
  EXPECT_EQ(result_.struct_size, kV2ResultSize);
  EXPECT_EQ(result_.sparse_reconstruction_abi_version, 2u);
  EXPECT_EQ(result_.registered_images, kNumImages);

  ColmapKitSparseReconstructionJob* job = nullptr;
  ASSERT_EQ(ColmapKitStartSparseReconstruction(
                reinterpret_cast<const ColmapKitSparseReconstructionConfig*>(
                    config.data()),
                &job),
            COLMAPKIT_STATUS_OK);
  EXPECT_EQ(ColmapKitWaitSparseReconstruction(
                job,
                reinterpret_cast<ColmapKitSparseReconstructionResult*>(
                    result.data())),
            COLMAPKIT_STATUS_OK);
  ColmapKitReleaseSparseReconstructionJob(job);
}

TEST_F(SparseReconstructionInputsTest, RejectsSizesBetweenVersions) {
  config_.struct_size = kV2ConfigSize + sizeof(void*);
  ExpectInvalid("partial");
  config_.struct_size = sizeof(config_);
  result_.struct_size = kV2ResultSize + sizeof(uint64_t);
  ExpectInvalid("partial");
}

TEST_F(SparseReconstructionInputsTest, MatchesOnlyTheImportedPairs) {
  std::set<std::pair<std::string, std::string>> expected;
  std::string list = "# hybrid pairs\n";
  for (size_t i = 0; i < names_.size(); ++i) {
    for (const size_t offset : {1, 3}) {
      if (i + offset < names_.size()) {
        expected.emplace(names_[i], names_[i + offset]);
        list += names_[i] + " " + names_[i + offset] + "\n";
      }
    }
  }
  const std::string path = WriteText("pairs.txt", list + "a.png b.png\n");
  std::vector<std::pair<size_t, size_t>> progress;
  config_.matcher = COLMAPKIT_MATCHER_IMPORTED_PAIRS;
  config_.match_list_path = path.c_str();
  config_.progress_user_data = &progress;
  config_.progress_callback = [](const ColmapKitProgressEvent* event,
                                 void* user_data) {
    if (event->stage == COLMAPKIT_PROGRESS_STAGE_MATCHING) {
      static_cast<std::vector<std::pair<size_t, size_t>>*>(user_data)
          ->emplace_back(event->current, event->total);
    }
  };

  ASSERT_EQ(Run(), COLMAPKIT_STATUS_OK) << result_.message;
  EXPECT_EQ(VerifiedPairs(), expected);
  EXPECT_EQ(result_.sparse_reconstruction_abi_version, 3u);
  EXPECT_EQ(result_.verified_image_pairs, expected.size());
  EXPECT_EQ(result_.registered_images, kNumImages);
  ASSERT_FALSE(progress.empty());
  EXPECT_EQ(progress.back(), std::make_pair(expected.size(), expected.size()));
}

TEST_F(SparseReconstructionInputsTest, RejectsUnusablePairLists) {
  config_.matcher = COLMAPKIT_MATCHER_IMPORTED_PAIRS;
  ExpectInvalid("match_list_path is required");
  config_.match_list_path = "/does/not/exist.txt";
  ExpectInvalid("match_list_path must be an existing file");
  const std::string path = WriteText("pairs.txt", "a.png b.png\n");
  config_.match_list_path = path.c_str();
  ExpectInvalid("None of the pairs");
}

TEST_F(SparseReconstructionInputsTest, SpatialMatchingUsesImportedPositions) {
  // Cameras 30 m apart along a street, so that the 100 m radius reaches three
  // neighbors on each side.
  std::vector<Eigen::Vector3d> offsets;
  for (size_t i = 0; i < names_.size(); ++i) {
    offsets.emplace_back(30.0 * double(i), 0, 0);
  }
  const auto positions = GPSTransform(GPSTransform::Ellipsoid::WGS84)
                             .ENUToEllipsoid(offsets, 38.0, -78.5, 200.0);
  std::ostringstream lines;
  lines << std::setprecision(12);
  std::set<std::pair<std::string, std::string>> expected;
  for (size_t i = 0; i < names_.size(); ++i) {
    lines << names_[i] << ' ' << positions[i].transpose() << '\n';
    for (size_t j = i + 1; j < std::min(names_.size(), i + 4); ++j) {
      expected.emplace(names_[i], names_[j]);
    }
  }
  const std::string path = WriteText("positions.txt", lines.str());
  config_.matcher = COLMAPKIT_MATCHER_SPATIAL;
  ExpectInvalid("Spatial matching found no image pairs");

  config_.position_prior_path = path.c_str();
  ASSERT_EQ(Run(), COLMAPKIT_STATUS_OK) << result_.message;
  EXPECT_EQ(VerifiedPairs(), expected);
  EXPECT_EQ(result_.imported_position_priors, kNumImages);

  // Importing again replaces the positions instead of adding a second set.
  ASSERT_EQ(Run(), COLMAPKIT_STATUS_OK) << result_.message;
  const auto priors = Database::Open(database_path_)->ReadAllPosePriors();
  EXPECT_EQ(priors.size(), kNumImages);
  for (const PosePrior& prior : priors) {
    EXPECT_EQ(prior.coordinate_system, PosePrior::CoordinateSystem::WGS84);
    EXPECT_NEAR(prior.position.x(), 38.0, 0.01);
  }
}

TEST_F(SparseReconstructionInputsTest, RejectsUnusablePositions) {
  const std::string path = WriteText("positions.txt", "other.png 38 -78 200\n");
  config_.position_prior_path = path.c_str();
  ExpectInvalid("does not name any image");
  WriteText("positions.txt", names_[0] + " -178 38 200\n");
  ExpectInvalid("not a latitude and longitude");
}

TEST_F(SparseReconstructionInputsTest,
       StartsFromInitialPosesAndKeepsTheirWorld) {
  // The caller's world is much larger than the normalized one that the mapper
  // uses, rotated and far from the origin.
  const Sim3d listed_from_truth(
      40.0,
      Eigen::Quaterniond(
          Eigen::AngleAxisd(0.7, Eigen::Vector3d(1, -2, 0.5).normalized())),
      Eigen::Vector3d(1000, -500, 30));
  const std::string path = WriteText(
      "poses.txt",
      "# IMAGE_NAME QW QX QY QZ TX TY TZ\n" +
          PoseLines(/*num_images=*/5, /*offset=*/1.0, listed_from_truth));
  config_.initial_pose_path = path.c_str();

  ASSERT_EQ(Run(), COLMAPKIT_STATUS_OK) << result_.message;
  EXPECT_EQ(result_.seeded_images, 5u);
  EXPECT_EQ(result_.num_models, 1u);
  // Images that are not listed join incrementally.
  EXPECT_EQ(result_.registered_images, kNumImages);
  EXPECT_LT(result_.mean_reprojection_error, 0.1);

  Reconstruction model;
  model.Read(std::filesystem::path(output_path_) / "0");
  EXPECT_FALSE(ExistsFile(std::filesystem::path(output_path_) / "images.bin"));
  for (const std::string& name : names_) {
    const Rigid3d expected = TransformCameraWorld(
        listed_from_truth, truth_.FindImageWithName(name)->CamFromWorld());
    const Rigid3d actual = model.FindImageWithName(name)->CamFromWorld();
    EXPECT_LT(RadToDeg(actual.rotation().angularDistance(expected.rotation())),
              1.0);
    EXPECT_LT((actual.TgtOriginInSrc() - expected.TgtOriginInSrc()).norm(),
              2.0);
  }
  const Point3D& point = model.Points3D().begin()->second;
  EXPECT_EQ(point.color, Eigen::Vector3ub(200, 100, 50));
}

TEST_F(SparseReconstructionInputsTest, SavesTheModelsPlacedSoFar) {
  const auto snapshots = directory_ / "nested" / "snapshots";
  // As Foundation writes the path of a folder.
  const std::string path = snapshots.string() + "/";
  config_.snapshot_path = path.c_str();
  config_.snapshot_frames_freq = -1;
  ExpectInvalid("snapshot_frames_freq");
  config_.snapshot_frames_freq = 2;

  ASSERT_EQ(Run(), COLMAPKIT_STATUS_OK) << result_.message;
  std::vector<std::filesystem::path> saves = GetDirList(snapshots);
  std::sort(saves.begin(), saves.end());
  ASSERT_GE(saves.size(), 2u);
  size_t num_images = 0;
  for (const auto& save : saves) {
    Reconstruction model;
    model.Read(save);
    EXPECT_GT(model.NumRegImages(), num_images);
    num_images = model.NumRegImages();
  }
  EXPECT_LE(num_images, kNumImages);
}

TEST_F(SparseReconstructionInputsTest, RejectsUnusableInitialPoses) {
  const std::string path =
      WriteText("poses.txt", names_[0] + " 1 0 0 0 0 0 0\n");
  config_.initial_pose_path = path.c_str();
  ExpectInvalid("at least three images");
  WriteText("poses.txt", names_[0] + " 10 20 30 1 0 0 0\n");
  ExpectInvalid("unit quaternion");
}

TEST_F(SparseReconstructionInputsTest, SharesOneCameraPerFolder) {
  // Real features are not needed: the mapper fails on blank images, after the
  // reader has assigned the cameras.
  const auto images = directory_ / "two-cameras";
  for (const std::string folder : {"left", "right"}) {
    CreateDirIfNotExists(images / folder, /*recursive=*/true);
    Bitmap bitmap(64, 48, /*as_rgb=*/false);
    bitmap.Fill(BitmapColor<uint8_t>(0));
    for (const std::string name : {"1.png", "2.png", "3.png"}) {
      ASSERT_TRUE(bitmap.Write(images / folder / name));
    }
  }
  const std::string image_path = images.string();
  const std::string database_path = (directory_ / "two-cameras.db").string();
  config_.image_path = image_path.c_str();
  config_.database_path = database_path.c_str();
  config_.single_camera_per_folder = 1;
  ExpectInvalid("cannot be combined");

  config_.single_camera = 0;
  EXPECT_EQ(Run(), COLMAPKIT_STATUS_RUNTIME_ERROR);
  const auto database = Database::Open(database_path);
  EXPECT_EQ(database->NumCameras(), 2);
  for (const Image& image : database->ReadAllImages()) {
    EXPECT_EQ(image.CameraId(),
              database
                  ->ReadImageWithName(
                      image.Name().substr(0, image.Name().find('/')) + "/1.png")
                  ->CameraId());
  }
}

}  // namespace
}  // namespace colmap
