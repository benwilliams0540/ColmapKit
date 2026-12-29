// SiftMetal.mm - Metal-accelerated SIFT feature extraction.
// Objective-C++ port of SIFTMetal Swift library by Luke Van In, incorporating
// the cross-octave batching, simdgroup descriptor, safe-math, and lazy
// aspect-aware pyramid improvements from lanxinger/colmap-metal@fa505557,
// with offline-embedded metallib loading.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>

#include "SiftMetal.h"

// Shared C headers for Metal shader parameter structs.
#include "include/ConvolutionSeries.h"
#include "include/NearestNeighbor.h"
#include "include/SIFTDescriptor.h"
#include "include/SIFTExtrema.h"
#include "include/SIFTInterpolate.h"
#include "include/SIFTOrientation.h"
#include "include/SeedStage.h"

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <numeric>
#include <string>
#include <utility>
#include <vector>

namespace sift_metal {

extern const unsigned char kSiftMetalLibraryData[];
extern const size_t kSiftMetalLibraryDataSize;

static constexpr int kMinExtremaCapacity = 65536;
static constexpr int kMinKeypointCapacity = 4096;
static constexpr int kMinDescriptorCapacity = 8192;

static std::string NSErrorToString(NSError* error) {
  if (!error) {
    return "";
  }
  NSString* desc = error.localizedDescription;
  return desc ? std::string(desc.UTF8String) : "unknown Metal error";
}

// ---------------------------------------------------------------------------
// Helper: compute 1D Gaussian kernel weights.
// ---------------------------------------------------------------------------
static std::vector<float> GaussianWeights(float sigma) {
  int radius = static_cast<int>(std::ceil(4.0f * sigma));
  int size = radius * 2 + 1;
  std::vector<float> weights(size);
  float sum = 0.0f;
  float ss = sigma * sigma;
  for (int k = -radius; k <= radius; ++k) {
    float w = std::exp(-0.5f * (float(k * k) / ss));
    weights[k + radius] = w;
    sum += w;
  }
  for (auto& w : weights) {
    w /= sum;
  }
  return weights;
}

// ---------------------------------------------------------------------------
// Octave: manages textures and buffers for one octave of the pyramid.
// ---------------------------------------------------------------------------
struct Octave {
  int o = 0;           // octave index
  float delta = 0.0f;  // sampling distance
  // Logical dimensions of the current image at this octave. Textures are
  // reused while the current image fits within the bounded pixel capacity.
  int width = 0, height = 0;
  int num_scales = 0;  // scales per octave (typically 3)
  std::vector<float> sigmas;  // sigma values for each gaussian

  id<MTLTexture> gaussianTextures = nil;    // 2DArray [num_scales+3]
  id<MTLTexture> differenceTextures = nil;  // 2DArray [num_scales+2]
  id<MTLBuffer> downscaleParamsBuffer = nil;

  // Buffers for extrema detection
  id<MTLBuffer> extremaOutputBuffer = nil;
  id<MTLBuffer> extremaIndexBuffer = nil;
  id<MTLBuffer> extremaParamsBuffer = nil;

  // Buffers for interpolation
  id<MTLBuffer> interpolateOutputBuffer = nil;
  id<MTLBuffer> interpolateParamsBuffer = nil;

  // Buffers for orientation
  id<MTLBuffer> orientationInputBuffer = nil;
  id<MTLBuffer> orientationOutputBuffer = nil;
  id<MTLBuffer> orientationParamsBuffer = nil;

  // Buffers for descriptors
  id<MTLBuffer> descriptorInputBuffer = nil;
  id<MTLBuffer> descriptorOutputBuffer = nil;
  id<MTLBuffer> descriptorParamsBuffer = nil;

  // Convolution kernel weights buffers for Gaussian series blur
  struct ConvPair {
    id<MTLBuffer> paramsX = nil;
    id<MTLBuffer> paramsY = nil;
  };
  std::vector<ConvPair> convPairs;
  id<MTLTexture> convWorkTexture = nil;  // private storage 2DArray[1]
};

struct DetectedKeypoint {
  Keypoint keypoint;
  int scale = 0;
  float sub_scale = 0.0f;
};

static bool OctaveResourcesReady(const Octave& oct) {
  if (!oct.gaussianTextures || !oct.differenceTextures ||
      !oct.downscaleParamsBuffer || !oct.convWorkTexture ||
      !oct.extremaOutputBuffer || !oct.extremaIndexBuffer ||
      !oct.extremaParamsBuffer || !oct.interpolateOutputBuffer ||
      !oct.interpolateParamsBuffer || !oct.orientationInputBuffer ||
      !oct.orientationOutputBuffer || !oct.orientationParamsBuffer ||
      !oct.descriptorInputBuffer || !oct.descriptorOutputBuffer ||
      !oct.descriptorParamsBuffer) {
    return false;
  }
  for (const auto& pair : oct.convPairs) {
    if (!pair.paramsX || !pair.paramsY) {
      return false;
    }
  }
  return true;
}

static bool OctavesResourcesReady(const std::vector<Octave>& octaves) {
  for (const auto& oct : octaves) {
    if (!OctaveResourcesReady(oct)) {
      return false;
    }
  }
  return true;
}

static id<MTLTexture> MakeTexture2D(id<MTLDevice> device,
                                    int w,
                                    int h,
                                    MTLPixelFormat fmt,
                                    MTLStorageMode storage) {
  MTLTextureDescriptor* desc =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                         width:w
                                                        height:h
                                                     mipmapped:NO];
  desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
  desc.storageMode = storage;
  return [device newTextureWithDescriptor:desc];
}

static id<MTLTexture> MakeTexture2DArray(id<MTLDevice> device,
                                         int w,
                                         int h,
                                         int arrayLen,
                                         MTLPixelFormat fmt,
                                         MTLStorageMode storage) {
  MTLTextureDescriptor* desc = [[MTLTextureDescriptor alloc] init];
  desc.textureType = MTLTextureType2DArray;
  desc.pixelFormat = fmt;
  desc.width = w;
  desc.height = h;
  desc.arrayLength = arrayLen;
  desc.mipmapLevelCount = 1;
  desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
  desc.storageMode = storage;
  return [device newTextureWithDescriptor:desc];
}

// ---------------------------------------------------------------------------
// SiftMetalExtractorImpl
// ---------------------------------------------------------------------------
class SiftMetalExtractorImpl {
 public:
  bool Init(const Options& opts, int initial_w, int initial_h);
  bool Extract(const uint8_t* data, int w, int h, ExtractResult* result);
  const StatusReport& LastStatus() const { return last_status_; }

 private:
  void ResetStatus(const std::string& stage);
  void AddStatusMessage(StatusSeverity severity,
                        const std::string& stage,
                        const std::string& message,
                        const std::string& detail = "");
  bool Fail(const std::string& stage,
            const std::string& message,
            const std::string& detail = "");
  id<MTLLibrary> LoadMetalLibrary(id<MTLDevice> device);
  id<MTLComputePipelineState> MakePipeline(const char* name);
  bool CommitAndWait(id<MTLCommandBuffer> commandBuffer,
                     const std::string& stage);

  void SetupOctaves(int w, int h);
  void ResetSizeDependentResources();
  void ConfigureForSize(int w, int h);
  void SetupOctave(Octave& oct,
                   int o,
                   float delta,
                   int w,
                   int h,
                   int num_scales,
                   const std::vector<float>& sigmas);

  void EncodeSeedTexture(id<MTLComputeCommandEncoder> enc,
                         id<MTLTexture> outputTexture);
  void EncodeOctave(id<MTLComputeCommandEncoder> enc,
                    Octave& oct,
                    id<MTLTexture> inputTexture);
  void EncodeGaussianSeries(id<MTLComputeCommandEncoder> enc, Octave& oct);
  void EncodeDifferences(id<MTLComputeCommandEncoder> enc, Octave& oct);
  void EncodeExtrema(id<MTLComputeCommandEncoder> enc, Octave& oct);

  int ReadExtremaCount(Octave& oct);
  void EncodeInterpolateKeypoints(id<MTLComputeCommandEncoder> enc,
                                  Octave& oct,
                                  int extrema_count);
  void ReadInterpolatedKeypoints(Octave& oct,
                                 int extrema_count,
                                 std::vector<DetectedKeypoint>* keypoints);
  int PrepareOrientationInputs(Octave& oct,
                               const std::vector<DetectedKeypoint>& keypoints);
  void EncodeOrientations(id<MTLComputeCommandEncoder> enc,
                          Octave& oct,
                          int count);
  void ReadOrientations(Octave& oct,
                        int count,
                        const std::vector<DetectedKeypoint>& keypoints,
                        std::vector<std::pair<int, float>>* oriented);
  int PrepareDescriptorInputs(
      Octave& oct,
      const std::vector<DetectedKeypoint>& keypoints,
      const std::vector<std::pair<int, float>>& oriented);
  void EncodeDescriptors(id<MTLComputeCommandEncoder> enc,
                         Octave& oct,
                         int count);
  void ReadDescriptors(Octave& oct,
                       int count,
                       const std::vector<DetectedKeypoint>& keypoints,
                       const std::vector<std::pair<int, float>>& oriented,
                       ExtractResult* result);

  // Metal objects
  id<MTLDevice> device_ = nil;
  id<MTLCommandQueue> commandQueue_ = nil;
  id<MTLLibrary> library_ = nil;

  // Compute pipelines
  id<MTLComputePipelineState> bilinearUpScalePipeline_ = nil;
  id<MTLComputePipelineState> nearestNeighborDownScalePipeline_ = nil;
  id<MTLComputePipelineState> convolutionXPipeline_ = nil;
  id<MTLComputePipelineState> convolutionYPipeline_ = nil;
  id<MTLComputePipelineState> convolutionSeriesXPipeline_ = nil;
  id<MTLComputePipelineState> convolutionSeriesYPipeline_ = nil;
  id<MTLComputePipelineState> subtractPipeline_ = nil;
  id<MTLComputePipelineState> siftExtremaListPipeline_ = nil;
  id<MTLComputePipelineState> siftInterpolatePipeline_ = nil;
  id<MTLComputePipelineState> siftOrientationPipeline_ = nil;
  id<MTLComputePipelineState> siftDescriptorsPipeline_ = nil;

  // Seed textures
  id<MTLTexture> luminosityTexture_ = nil;    // R8Unorm, input size
  id<MTLTexture> scaledTexture_ = nil;        // R32Float, seed size
  id<MTLTexture> seedConvWorkTexture_ = nil;  // R32Float, seed size, private

  // Seed-stage parameter buffers
  id<MTLBuffer> seedConvWeightsBuffer_ = nil;
  id<MTLBuffer> seedConvParamsBuffer_ = nil;
  id<MTLBuffer> bilinearParamsBuffer_ = nil;
  int seed_conv_weight_count_ = 0;

  // Octaves
  std::vector<Octave> octaves_;

  // Options & dimensions
  Options options_;
  int extrema_capacity_ = kMinExtremaCapacity;
  int keypoint_capacity_ = kMinKeypointCapacity;
  int descriptor_capacity_ = kMinDescriptorCapacity;
  float sigma_min_ = 0.8f;
  float delta_min_ = 0.5f;
  float sigma_input_ = 0.5f;
  int input_w_ = 0, input_h_ = 0;
  int seed_w_ = 0, seed_h_ = 0;
  int alloc_w_ = 0, alloc_h_ = 0;
  size_t num_active_octaves_ = 0;
  std::string device_name_;
  StatusReport last_status_;
};

void SiftMetalExtractorImpl::ResetStatus(const std::string& stage) {
  last_status_ = StatusReport{};
  last_status_.ok = true;
  last_status_.stage = stage;
  last_status_.device_name = device_name_;
  last_status_.capacity.extrema_capacity = extrema_capacity_;
}

void SiftMetalExtractorImpl::AddStatusMessage(StatusSeverity severity,
                                              const std::string& stage,
                                              const std::string& message,
                                              const std::string& detail) {
  last_status_.messages.push_back(StatusMessage{severity, stage, message, detail});
  if (severity == StatusSeverity::kError) {
    last_status_.ok = false;
    last_status_.stage = stage;
    last_status_.message = detail.empty() ? message : (message + " (" + detail + ")");
  }
}

bool SiftMetalExtractorImpl::Fail(const std::string& stage,
                                  const std::string& message,
                                  const std::string& detail) {
  AddStatusMessage(StatusSeverity::kError, stage, message, detail);
  return false;
}

id<MTLLibrary> SiftMetalExtractorImpl::LoadMetalLibrary(id<MTLDevice> device) {
  // Honor explicit environment overrides first for shader development.
  const char* env_override = std::getenv("COLMAP_SIFT_METAL_METALLIB");
  if (!env_override || env_override[0] == '\0') {
    env_override = std::getenv("COLMAP_SIFT_METAL_METALLIB_PATH");
  }
  if (env_override && env_override[0] != '\0') {
    std::string path_str(env_override);
    MetallibPathAttempt attempt;
    attempt.path = path_str;
    NSString* ns_path = [NSString stringWithUTF8String:path_str.c_str()];
    attempt.exists =
        ns_path != nil &&
        [[NSFileManager defaultManager] fileExistsAtPath:ns_path];
    if (!attempt.exists) {
      attempt.error = "file does not exist";
      last_status_.metallib_path_attempts.push_back(attempt);
      AddStatusMessage(StatusSeverity::kError,
                       "init.metallib",
                       "Configured SiftMetal metallib override not found",
                       path_str);
      return nil;
    }
    NSError* error = nil;
    id<MTLLibrary> library =
        [device newLibraryWithURL:[NSURL fileURLWithPath:ns_path] error:&error];
    attempt.loaded = (library != nil);
    if (!library) {
      attempt.error = NSErrorToString(error);
      last_status_.metallib_path_attempts.push_back(attempt);
      AddStatusMessage(StatusSeverity::kError,
                       "init.metallib",
                       "Failed to load SiftMetal metallib override",
                       attempt.error);
      return nil;
    }
    last_status_.metallib_path_attempts.push_back(attempt);
    return library;
  }

  // Default path: load offline-compiled embedded metallib bytes directly.
  MetallibPathAttempt embedded_attempt;
  embedded_attempt.path = "<embedded:sift.metallib>";
  embedded_attempt.exists = (kSiftMetalLibraryDataSize > 0);
  if (!embedded_attempt.exists) {
    embedded_attempt.error = "embedded sift.metallib is empty";
    last_status_.metallib_path_attempts.push_back(embedded_attempt);
    AddStatusMessage(StatusSeverity::kError,
                     "init.metallib",
                     "Embedded SiftMetal metallib is empty");
    return nil;
  }

  NSError* error = nil;
  dispatch_data_t data = dispatch_data_create(kSiftMetalLibraryData,
                                              kSiftMetalLibraryDataSize,
                                              nullptr,
                                              DISPATCH_DATA_DESTRUCTOR_DEFAULT);
  id<MTLLibrary> library = [device newLibraryWithData:data error:&error];
  embedded_attempt.loaded = (library != nil);
  if (!library) {
    embedded_attempt.error = NSErrorToString(error);
    last_status_.metallib_path_attempts.push_back(embedded_attempt);
    AddStatusMessage(StatusSeverity::kError,
                     "init.metallib",
                     "Failed to load embedded SiftMetal metallib",
                     embedded_attempt.error);
    return nil;
  }
  last_status_.metallib_path_attempts.push_back(embedded_attempt);
  return library;
}

id<MTLComputePipelineState> SiftMetalExtractorImpl::MakePipeline(
    const char* name) {
  NSString* nsName = [NSString stringWithUTF8String:name];
  id<MTLFunction> func = [library_ newFunctionWithName:nsName];
  if (!func) {
    AddStatusMessage(StatusSeverity::kError,
                     "init.pipeline",
                     std::string("Failed to find Metal function '") + name + "'");
    return nil;
  }
  NSError* error = nil;
  id<MTLComputePipelineState> ps =
      [device_ newComputePipelineStateWithFunction:func error:&error];
  if (!ps || error) {
    AddStatusMessage(StatusSeverity::kError,
                     "init.pipeline",
                     std::string("Failed to create pipeline for '") + name + "'",
                     NSErrorToString(error));
    return nil;
  }
  return ps;
}

bool SiftMetalExtractorImpl::CommitAndWait(id<MTLCommandBuffer> commandBuffer,
                                           const std::string& stage) {
  if (!commandBuffer) {
    return Fail(stage, "Failed to create Metal command buffer");
  }
  [commandBuffer commit];
  [commandBuffer waitUntilCompleted];
  if (commandBuffer.error) {
    return Fail(stage,
                "Metal command buffer failed",
                NSErrorToString(commandBuffer.error));
  }
  return true;
}

// ---------------------------------------------------------------------------
// Init
// ---------------------------------------------------------------------------
bool SiftMetalExtractorImpl::Init(const Options& opts,
                                  int initial_w,
                                  int initial_h) {
  ResetStatus("init");
  last_status_.requested_max_image_width = initial_w;
  last_status_.requested_max_image_height = initial_h;

  if (initial_w <= 0 || initial_h <= 0 ||
      (opts.first_octave != -1 && opts.first_octave != 0) ||
      opts.scales_per_octave <= 0 || opts.max_num_features <= 0 ||
      !std::isfinite(opts.peak_threshold) || opts.peak_threshold <= 0.0f ||
      !std::isfinite(opts.edge_threshold) || opts.edge_threshold <= 0.0f ||
      (!opts.upright && opts.max_num_orientations <= 0)) {
    return Fail("init.options", "Invalid SiftMetal extractor options");
  }

  options_ = opts;
  const int max_num_features = options_.max_num_features;
  const int max_num_orientations =
      options_.upright ? 1 : std::max(1, options_.max_num_orientations);
  const int64_t requested_descriptors =
      static_cast<int64_t>(max_num_features) * max_num_orientations;
  if (requested_descriptors > std::numeric_limits<int>::max()) {
    return Fail("init.options", "Requested descriptor capacity overflows int");
  }

  const int requested_descriptor_capacity =
      static_cast<int>(requested_descriptors);
  extrema_capacity_ = static_cast<int>(std::min<int64_t>(
      std::max<int64_t>(kMinExtremaCapacity,
                        static_cast<int64_t>(max_num_features) * 8LL),
      std::numeric_limits<int>::max() /
          static_cast<int64_t>(sizeof(SIFTInterpolateOutputKeypoint))));
  keypoint_capacity_ = std::max(kMinKeypointCapacity, max_num_features);
  descriptor_capacity_ =
      std::max(kMinDescriptorCapacity, requested_descriptor_capacity);
  last_status_.capacity.extrema_capacity = extrema_capacity_;

  device_ = MTLCreateSystemDefaultDevice();
  if (!device_) {
    return Fail("init.device", "No default Metal device is available");
  }
  device_name_ = device_.name ? std::string(device_.name.UTF8String) : "";
  last_status_.device_name = device_name_;

  commandQueue_ = [device_ newCommandQueue];
  if (!commandQueue_) {
    return Fail("init.queue", "Failed to create Metal command queue");
  }

  library_ = LoadMetalLibrary(device_);
  if (!library_) {
    return false;
  }

  bilinearUpScalePipeline_ = MakePipeline("bilinearUpScale");
  nearestNeighborDownScalePipeline_ = MakePipeline("nearestNeighborDownScale");
  convolutionXPipeline_ = MakePipeline("convolutionX");
  convolutionYPipeline_ = MakePipeline("convolutionY");
  convolutionSeriesXPipeline_ = MakePipeline("convolutionSeriesX");
  convolutionSeriesYPipeline_ = MakePipeline("convolutionSeriesY");
  subtractPipeline_ = MakePipeline("subtract");
  siftExtremaListPipeline_ = MakePipeline("siftExtremaList");
  siftInterpolatePipeline_ = MakePipeline("siftInterpolate");
  siftOrientationPipeline_ = MakePipeline("siftOrientation");
  siftDescriptorsPipeline_ = MakePipeline("siftDescriptors");

  if (!bilinearUpScalePipeline_ || !nearestNeighborDownScalePipeline_ ||
      !convolutionXPipeline_ || !convolutionYPipeline_ ||
      !convolutionSeriesXPipeline_ || !convolutionSeriesYPipeline_ ||
      !subtractPipeline_ || !siftExtremaListPipeline_ ||
      !siftInterpolatePipeline_ || !siftOrientationPipeline_ ||
      !siftDescriptorsPipeline_) {
    return false;
  }

  delta_min_ = (opts.first_octave == -1) ? 0.5f : 1.0f;
  // VLFeat and the descriptor shader use a base sigma of 1.6 octave texels.
  // Store sigma in input-image coordinates, including without 2x upscaling.
  sigma_min_ = 1.6f * delta_min_;

  input_w_ = initial_w;
  input_h_ = initial_h;
  alloc_w_ = initial_w;
  alloc_h_ = initial_h;
  seed_w_ = static_cast<int>(float(initial_w) / delta_min_);
  seed_h_ = static_cast<int>(float(initial_h) / delta_min_);

  luminosityTexture_ = MakeTexture2D(
      device_, initial_w, initial_h, MTLPixelFormatR8Unorm, MTLStorageModeShared);
  scaledTexture_ = MakeTexture2D(
      device_, seed_w_, seed_h_, MTLPixelFormatR32Float, MTLStorageModePrivate);
  seedConvWorkTexture_ = MakeTexture2D(
      device_, seed_w_, seed_h_, MTLPixelFormatR32Float, MTLStorageModePrivate);

  float sigma_seed =
      std::sqrt(sigma_min_ * sigma_min_ - sigma_input_ * sigma_input_) /
      delta_min_;
  auto seedWeights = GaussianWeights(sigma_seed);
  seedConvWeightsBuffer_ =
      [device_ newBufferWithBytes:seedWeights.data()
                           length:seedWeights.size() * sizeof(float)
                          options:MTLResourceStorageModeShared];
  seed_conv_weight_count_ = static_cast<int>(seedWeights.size());
  seedConvParamsBuffer_ =
      [device_ newBufferWithLength:sizeof(SeedConvolutionParameters)
                           options:MTLResourceStorageModeShared];
  bilinearParamsBuffer_ =
      [device_ newBufferWithLength:sizeof(BilinearUpScaleParameters)
                           options:MTLResourceStorageModeShared];

  if (!luminosityTexture_ || !scaledTexture_ || !seedConvWorkTexture_ ||
      !seedConvWeightsBuffer_ || !seedConvParamsBuffer_ ||
      !bilinearParamsBuffer_) {
    return Fail("init.resources", "Failed to allocate SiftMetal seed resources");
  }

  SetupOctaves(initial_w, initial_h);
  if (!OctavesResourcesReady(octaves_)) {
    return Fail("init.octaves", "Failed to allocate SiftMetal octave resources");
  }
  ConfigureForSize(initial_w, initial_h);

  last_status_.image_width = input_w_;
  last_status_.image_height = input_h_;
  last_status_.seed_width = seed_w_;
  last_status_.seed_height = seed_h_;
  return true;
}

// ---------------------------------------------------------------------------
// SetupOctaves
// ---------------------------------------------------------------------------
void SiftMetalExtractorImpl::SetupOctaves(int w, int h) {
  int num_octaves = options_.num_octaves;
  const int seed_w = static_cast<int>(float(w) / delta_min_);
  const int seed_h = static_cast<int>(float(h) / delta_min_);
  int max_usable_octaves = 0;
  for (int ow = seed_w, oh = seed_h; ow >= 8 && oh >= 8; ow /= 2, oh /= 2) {
    ++max_usable_octaves;
  }

  if (num_octaves <= 0) {
    int seed_min = std::min(seed_w, seed_h);
    num_octaves =
        static_cast<int>(std::floor(std::log2(float(seed_min)))) - 3;
    num_octaves = std::max(1, num_octaves);
  } else {
    num_octaves = std::min(num_octaves, max_usable_octaves);
  }

  octaves_.clear();
  octaves_.reserve(num_octaves);
  for (int o = 0; o < num_octaves; ++o) {
    float delta = delta_min_ * std::pow(2.0f, float(o));
    int ow = static_cast<int>(float(w) / delta);
    int oh = static_cast<int>(float(h) / delta);
    if (ow < 8 || oh < 8) {
      break;
    }

    int ns = options_.scales_per_octave;
    std::vector<float> sigmas;
    for (int s = 0; s < ns + 3; ++s) {
      float ratio = delta / delta_min_;
      float scale = std::pow(2.0f, float(s) / float(ns));
      sigmas.push_back(ratio * sigma_min_ * scale);
    }

    octaves_.emplace_back();
    SetupOctave(octaves_.back(), o, delta, ow, oh, ns, sigmas);
  }
}

void SiftMetalExtractorImpl::ResetSizeDependentResources() {
  luminosityTexture_ = nil;
  scaledTexture_ = nil;
  seedConvWorkTexture_ = nil;
  octaves_.clear();
  input_w_ = 0;
  input_h_ = 0;
  seed_w_ = 0;
  seed_h_ = 0;
  alloc_w_ = 0;
  alloc_h_ = 0;
  num_active_octaves_ = 0;
}

void SiftMetalExtractorImpl::SetupOctave(Octave& oct,
                                         int o,
                                         float delta,
                                         int w,
                                         int h,
                                         int num_scales,
                                         const std::vector<float>& sigmas) {
  oct.o = o;
  oct.delta = delta;
  oct.width = w;
  oct.height = h;
  oct.num_scales = num_scales;
  oct.sigmas = sigmas;

  int numGaussians = num_scales + 3;
  int numDifferences = num_scales + 2;

  oct.gaussianTextures = MakeTexture2DArray(
      device_, w, h, numGaussians, MTLPixelFormatR32Float, MTLStorageModePrivate);
  oct.differenceTextures = MakeTexture2DArray(
      device_, w, h, numDifferences, MTLPixelFormatR32Float, MTLStorageModePrivate);
  NearestNeighborScaleParameters downscale_params = {};
  downscale_params.inputSlice = static_cast<int32_t>(num_scales);
  downscale_params.outputSlice = 0;
  downscale_params.inputWidth = static_cast<int32_t>(w * 2);
  downscale_params.inputHeight = static_cast<int32_t>(h * 2);
  downscale_params.outputWidth = static_cast<int32_t>(w);
  downscale_params.outputHeight = static_cast<int32_t>(h);
  oct.downscaleParamsBuffer =
      [device_ newBufferWithBytes:&downscale_params
                           length:sizeof(NearestNeighborScaleParameters)
                          options:MTLResourceStorageModeShared];

  oct.convWorkTexture = MakeTexture2DArray(
      device_, w, h, 1, MTLPixelFormatR32Float, MTLStorageModePrivate);

  oct.convPairs.resize(numGaussians - 1);
  for (int s = 1; s < numGaussians; ++s) {
    float sa = sigmas[s - 1];
    float sb = sigmas[s];
    float rho = std::sqrt(sb * sb - sa * sa) / delta;
    auto weights = GaussianWeights(rho);
    constexpr size_t kMaxOddWeights =
        CONVOLUTION_WEIGHTS_LENGTH -
        ((CONVOLUTION_WEIGHTS_LENGTH % 2 == 0) ? 1 : 0);
    size_t weight_offset = 0;
    size_t weight_count = weights.size();
    if (weight_count > kMaxOddWeights) {
      weight_offset = (weight_count - kMaxOddWeights) / 2;
      weight_count = kMaxOddWeights;
      float weight_sum = 0.0f;
      for (size_t k = 0; k < weight_count; ++k) {
        weight_sum += weights[weight_offset + k];
      }
      if (weight_sum > 0.0f) {
        for (size_t k = 0; k < weight_count; ++k) {
          weights[weight_offset + k] /= weight_sum;
        }
      }
    }

    ConvolutionParameters paramsX = {};
    paramsX.inputDepth = static_cast<int32_t>(s - 1);
    paramsX.outputDepth = 0;
    paramsX.count = static_cast<int32_t>(weight_count);
    paramsX.width = static_cast<int32_t>(w);
    paramsX.height = static_cast<int32_t>(h);
    std::memcpy(paramsX.weights,
                weights.data() + weight_offset,
                weight_count * sizeof(float));
    oct.convPairs[s - 1].paramsX =
        [device_ newBufferWithBytes:&paramsX
                             length:sizeof(ConvolutionParameters)
                            options:MTLResourceStorageModeShared];

    ConvolutionParameters paramsY = {};
    paramsY.inputDepth = 0;
    paramsY.outputDepth = static_cast<int32_t>(s);
    paramsY.count = static_cast<int32_t>(weight_count);
    paramsY.width = static_cast<int32_t>(w);
    paramsY.height = static_cast<int32_t>(h);
    std::memcpy(paramsY.weights,
                weights.data() + weight_offset,
                weight_count * sizeof(float));
    oct.convPairs[s - 1].paramsY =
        [device_ newBufferWithBytes:&paramsY
                             length:sizeof(ConvolutionParameters)
                            options:MTLResourceStorageModeShared];
  }

  oct.extremaOutputBuffer =
      [device_ newBufferWithLength:extrema_capacity_ * sizeof(SIFTExtremaResult)
                           options:MTLResourceStorageModeShared];
  oct.extremaIndexBuffer =
      [device_ newBufferWithLength:sizeof(uint32_t)
                           options:MTLResourceStorageModeShared];
  SIFTExtremaParameters extrema_params = {};
  extrema_params.capacity = static_cast<uint32_t>(extrema_capacity_);
  extrema_params.peakThreshold = options_.peak_threshold;
  oct.extremaParamsBuffer =
      [device_ newBufferWithBytes:&extrema_params
                           length:sizeof(SIFTExtremaParameters)
                          options:MTLResourceStorageModeShared];

  oct.interpolateOutputBuffer =
      [device_ newBufferWithLength:extrema_capacity_ *
                                   sizeof(SIFTInterpolateOutputKeypoint)
                           options:MTLResourceStorageModeShared];
  oct.interpolateParamsBuffer =
      [device_ newBufferWithLength:sizeof(SIFTInterpolateParameters)
                           options:MTLResourceStorageModeShared];

  oct.orientationInputBuffer =
      [device_ newBufferWithLength:keypoint_capacity_ *
                                   sizeof(SIFTOrientationKeypoint)
                           options:MTLResourceStorageModeShared];
  oct.orientationOutputBuffer =
      [device_ newBufferWithLength:keypoint_capacity_ *
                                   sizeof(SIFTOrientationResult)
                           options:MTLResourceStorageModeShared];
  oct.orientationParamsBuffer =
      [device_ newBufferWithLength:sizeof(SIFTOrientationParameters)
                           options:MTLResourceStorageModeShared];

  oct.descriptorInputBuffer =
      [device_ newBufferWithLength:descriptor_capacity_ *
                                   sizeof(SIFTDescriptorInput)
                           options:MTLResourceStorageModeShared];
  oct.descriptorOutputBuffer =
      [device_ newBufferWithLength:descriptor_capacity_ *
                                   sizeof(SIFTDescriptorResult)
                           options:MTLResourceStorageModeShared];
  oct.descriptorParamsBuffer =
      [device_ newBufferWithLength:sizeof(SIFTDescriptorParameters)
                           options:MTLResourceStorageModeShared];
}

void SiftMetalExtractorImpl::ConfigureForSize(int w, int h) {
  input_w_ = w;
  input_h_ = h;
  seed_w_ = static_cast<int>(float(w) / delta_min_);
  seed_h_ = static_cast<int>(float(h) / delta_min_);

  auto* bilinear =
      static_cast<BilinearUpScaleParameters*>(bilinearParamsBuffer_.contents);
  bilinear->inputWidth = static_cast<int32_t>(w);
  bilinear->inputHeight = static_cast<int32_t>(h);
  bilinear->outputWidth = static_cast<int32_t>(seed_w_);
  bilinear->outputHeight = static_cast<int32_t>(seed_h_);

  auto* seedConv =
      static_cast<SeedConvolutionParameters*>(seedConvParamsBuffer_.contents);
  seedConv->count = static_cast<int32_t>(seed_conv_weight_count_);
  seedConv->width = static_cast<int32_t>(seed_w_);
  seedConv->height = static_cast<int32_t>(seed_h_);

  int num_octaves = options_.num_octaves;
  if (num_octaves <= 0) {
    const int seed_min = std::min(seed_w_, seed_h_);
    num_octaves =
        static_cast<int>(std::floor(std::log2(float(seed_min)))) - 3;
    num_octaves = std::max(1, num_octaves);
  } else {
    int max_usable_octaves = 0;
    for (int ow = seed_w_, oh = seed_h_; ow >= 8 && oh >= 8;
         ow /= 2, oh /= 2) {
      ++max_usable_octaves;
    }
    num_octaves = std::min(num_octaves, max_usable_octaves);
  }
  num_octaves = std::min<int>(num_octaves, static_cast<int>(octaves_.size()));

  num_active_octaves_ = 0;
  int prev_w = seed_w_;
  int prev_h = seed_h_;
  for (int o = 0; o < num_octaves; ++o) {
    const float delta = delta_min_ * std::pow(2.0f, float(o));
    const int ow = static_cast<int>(float(w) / delta);
    const int oh = static_cast<int>(float(h) / delta);
    if (ow < 8 || oh < 8) {
      break;
    }

    Octave& oct = octaves_[o];
    oct.width = ow;
    oct.height = oh;
    for (auto& pair : oct.convPairs) {
      auto* px = static_cast<ConvolutionParameters*>(pair.paramsX.contents);
      px->width = static_cast<int32_t>(ow);
      px->height = static_cast<int32_t>(oh);
      auto* py = static_cast<ConvolutionParameters*>(pair.paramsY.contents);
      py->width = static_cast<int32_t>(ow);
      py->height = static_cast<int32_t>(oh);
    }
    auto* downscale = static_cast<NearestNeighborScaleParameters*>(
        oct.downscaleParamsBuffer.contents);
    downscale->inputWidth = static_cast<int32_t>(prev_w);
    downscale->inputHeight = static_cast<int32_t>(prev_h);
    downscale->outputWidth = static_cast<int32_t>(ow);
    downscale->outputHeight = static_cast<int32_t>(oh);

    prev_w = ow;
    prev_h = oh;
    ++num_active_octaves_;
  }
}

// ---------------------------------------------------------------------------
// Extract
// ---------------------------------------------------------------------------
bool SiftMetalExtractorImpl::Extract(const uint8_t* data,
                                     int w,
                                     int h,
                                     ExtractResult* result) {
  ResetStatus("extract");
  last_status_.image_width = w;
  last_status_.image_height = h;

  if (!result) {
    return Fail("extract.args", "Null ExtractResult pointer");
  }
  result->keypoints.clear();
  result->descriptors.clear();

  if (!data || w <= 0 || h <= 0) {
    Fail("extract.args", "Invalid image buffer or dimensions");
    result->status = last_status_;
    return false;
  }

  // Reuse a fitting pyramid unless its retained pixel area exceeds 2x the
  // input area. When growing, allocate the exact new shape so a landscape to
  // portrait switch never retains an oversized square pyramid.
  if (w != input_w_ || h != input_h_) {
    const int64_t input_area = static_cast<int64_t>(w) * h;
    const int64_t allocated_area = static_cast<int64_t>(alloc_w_) * alloc_h_;
    if (w > alloc_w_ || h > alloc_h_ || allocated_area > 2 * input_area) {
      ResetSizeDependentResources();
      alloc_w_ = w;
      alloc_h_ = h;
      const int seed_alloc_w = static_cast<int>(float(alloc_w_) / delta_min_);
      const int seed_alloc_h = static_cast<int>(float(alloc_h_) / delta_min_);

      luminosityTexture_ = MakeTexture2D(
          device_, alloc_w_, alloc_h_, MTLPixelFormatR8Unorm, MTLStorageModeShared);
      scaledTexture_ = MakeTexture2D(device_,
                                     seed_alloc_w,
                                     seed_alloc_h,
                                     MTLPixelFormatR32Float,
                                     MTLStorageModePrivate);
      seedConvWorkTexture_ = MakeTexture2D(device_,
                                           seed_alloc_w,
                                           seed_alloc_h,
                                           MTLPixelFormatR32Float,
                                           MTLStorageModePrivate);
      if (!luminosityTexture_ || !scaledTexture_ || !seedConvWorkTexture_) {
        ResetSizeDependentResources();
        Fail("extract.resize", "Failed to allocate resized SiftMetal textures");
        result->status = last_status_;
        return false;
      }

      SetupOctaves(alloc_w_, alloc_h_);
      if (!OctavesResourcesReady(octaves_)) {
        ResetSizeDependentResources();
        Fail("extract.resize", "Failed to allocate resized SiftMetal octaves");
        result->status = last_status_;
        return false;
      }
    }

    ConfigureForSize(w, h);
  }

  last_status_.seed_width = seed_w_;
  last_status_.seed_height = seed_h_;

  if (num_active_octaves_ == 0) {
    result->status = last_status_;
    return true;
  }

  MTLRegion region = MTLRegionMake2D(0, 0, w, h);
  [luminosityTexture_ replaceRegion:region
                        mipmapLevel:0
                          withBytes:data
                        bytesPerRow:w];

  // Phase 1: Scale-space pyramid + DoG + extrema in one compute encoder.
  {
    if (seed_w_ != octaves_[0].width || seed_h_ != octaves_[0].height) {
      Fail("extract.pyramid", "Seed dimensions do not match octave 0");
      result->status = last_status_;
      return false;
    }

    id<MTLCommandBuffer> cb = [commandQueue_ commandBuffer];
    if (!cb) {
      Fail("extract.pyramid", "Failed to create scale-space command buffer");
      result->status = last_status_;
      return false;
    }

    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) {
      Fail("extract.pyramid", "Failed to create scale-space compute encoder");
      result->status = last_status_;
      return false;
    }
    EncodeSeedTexture(enc, octaves_[0].gaussianTextures);
    EncodeOctave(enc, octaves_[0], nil);
    for (size_t i = 1; i < num_active_octaves_; ++i) {
      EncodeOctave(enc, octaves_[i], octaves_[i - 1].gaussianTextures);
    }
    [enc endEncoding];

    if (!CommitAndWait(cb, "extract.pyramid")) {
      result->status = last_status_;
      return false;
    }
  }

  // Phase 2: Cross-octave batched interpolation, orientation, and descriptors.
  const size_t num_octaves = num_active_octaves_;
  std::vector<int> extrema_counts(num_octaves, 0);
  std::vector<int> orientation_counts(num_octaves, 0);
  std::vector<int> descriptor_counts(num_octaves, 0);
  std::vector<std::vector<DetectedKeypoint>> oct_keypoints(num_octaves);
  std::vector<std::vector<std::pair<int, float>>> oct_oriented(num_octaves);

  // Stage 1: interpolate extrema across all octaves in one command buffer.
  {
    id<MTLCommandBuffer> cb = [commandQueue_ commandBuffer];
    if (!cb) {
      Fail("extract.interpolate", "Failed to create interpolation command buffer");
      result->status = last_status_;
      return false;
    }
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) {
      Fail("extract.interpolate", "Failed to create interpolation encoder");
      result->status = last_status_;
      return false;
    }
    bool encoded = false;
    for (size_t i = 0; i < num_octaves; ++i) {
      const int extremaCount = ReadExtremaCount(octaves_[i]);
      extrema_counts[i] = extremaCount;
      if (extremaCount <= 0) {
        continue;
      }
      EncodeInterpolateKeypoints(enc, octaves_[i], extremaCount);
      encoded = true;
    }
    [enc endEncoding];
    if (encoded && !CommitAndWait(cb, "extract.interpolate")) {
      result->status = last_status_;
      return false;
    }
  }

  // Read converged keypoints and keep at most max_num_features unique
  // keypoints (largest scale first) before orientation/descriptor stages.
  size_t total_keypoints = 0;
  for (size_t i = 0; i < num_octaves; ++i) {
    if (extrema_counts[i] <= 0) {
      continue;
    }
    ReadInterpolatedKeypoints(
        octaves_[i], extrema_counts[i], &oct_keypoints[i]);
    total_keypoints += oct_keypoints[i].size();
  }
  if (options_.max_num_features > 0 &&
      total_keypoints > static_cast<size_t>(options_.max_num_features)) {
    struct Candidate {
      float sigma;
      size_t oct_idx;
      size_t kp_idx;
    };
    std::vector<Candidate> candidates;
    candidates.reserve(total_keypoints);
    for (size_t i = 0; i < num_octaves; ++i) {
      for (size_t j = 0; j < oct_keypoints[i].size(); ++j) {
        candidates.push_back({oct_keypoints[i][j].keypoint.sigma, i, j});
      }
    }
    const size_t limit = static_cast<size_t>(options_.max_num_features);
    last_status_.capacity.dropped_features +=
        static_cast<int64_t>(total_keypoints - limit);
    std::nth_element(candidates.begin(),
                     candidates.begin() + limit,
                     candidates.end(),
                     [](const Candidate& a, const Candidate& b) {
                       return a.sigma > b.sigma;
                     });
    std::vector<std::vector<size_t>> keep_indices(num_octaves);
    for (size_t k = 0; k < limit; ++k) {
      keep_indices[candidates[k].oct_idx].push_back(candidates[k].kp_idx);
    }
    for (size_t i = 0; i < num_octaves; ++i) {
      std::sort(keep_indices[i].begin(), keep_indices[i].end());
      std::vector<DetectedKeypoint> kept;
      kept.reserve(keep_indices[i].size());
      for (const size_t idx : keep_indices[i]) {
        kept.push_back(oct_keypoints[i][idx]);
      }
      oct_keypoints[i] = std::move(kept);
    }
  }

  // Stage 2: compute orientations across all octaves in one command buffer.
  if (options_.upright) {
    for (size_t i = 0; i < num_octaves; ++i) {
      oct_oriented[i].reserve(oct_keypoints[i].size());
      for (int k = 0; k < static_cast<int>(oct_keypoints[i].size()); ++k) {
        oct_oriented[i].emplace_back(k, 0.0f);
      }
    }
  } else {
    {
      id<MTLCommandBuffer> cb = [commandQueue_ commandBuffer];
      if (!cb) {
        Fail("extract.orientation", "Failed to create orientation command buffer");
        result->status = last_status_;
        return false;
      }
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      if (!enc) {
        Fail("extract.orientation", "Failed to create orientation encoder");
        result->status = last_status_;
        return false;
      }
      bool encoded = false;
      for (size_t i = 0; i < num_octaves; ++i) {
        if (oct_keypoints[i].empty()) {
          continue;
        }
        const int count =
            PrepareOrientationInputs(octaves_[i], oct_keypoints[i]);
        orientation_counts[i] = count;
        if (count <= 0) {
          continue;
        }
        EncodeOrientations(enc, octaves_[i], count);
        encoded = true;
      }
      [enc endEncoding];
      if (encoded && !CommitAndWait(cb, "extract.orientation")) {
        result->status = last_status_;
        return false;
      }
    }
    for (size_t i = 0; i < num_octaves; ++i) {
      if (orientation_counts[i] <= 0) {
        continue;
      }
      ReadOrientations(octaves_[i],
                       orientation_counts[i],
                       oct_keypoints[i],
                       &oct_oriented[i]);
    }
  }

  // Stage 3: compute descriptors across all octaves in one command buffer.
  {
    id<MTLCommandBuffer> cb = [commandQueue_ commandBuffer];
    if (!cb) {
      Fail("extract.descriptor", "Failed to create descriptor command buffer");
      result->status = last_status_;
      return false;
    }
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) {
      Fail("extract.descriptor", "Failed to create descriptor encoder");
      result->status = last_status_;
      return false;
    }
    bool encoded = false;
    for (size_t i = 0; i < num_octaves; ++i) {
      if (oct_oriented[i].empty()) {
        continue;
      }
      const int count = PrepareDescriptorInputs(
          octaves_[i], oct_keypoints[i], oct_oriented[i]);
      descriptor_counts[i] = count;
      if (count <= 0) {
        continue;
      }
      EncodeDescriptors(enc, octaves_[i], count);
      encoded = true;
    }
    [enc endEncoding];
    if (encoded && !CommitAndWait(cb, "extract.descriptor")) {
      result->status = last_status_;
      return false;
    }
  }

  // Stage 4: read back descriptors.
  size_t total_descriptors = 0;
  for (size_t i = 0; i < num_octaves; ++i) {
    total_descriptors += static_cast<size_t>(std::max(0, descriptor_counts[i]));
  }
  result->keypoints.reserve(total_descriptors);
  result->descriptors.reserve(total_descriptors * 128);
  for (size_t i = 0; i < num_octaves; ++i) {
    if (descriptor_counts[i] <= 0) {
      continue;
    }
    ReadDescriptors(octaves_[i],
                    descriptor_counts[i],
                    oct_keypoints[i],
                    oct_oriented[i],
                    result);
  }

  result->status = last_status_;
  return true;
}

void SiftMetalExtractorImpl::EncodeSeedTexture(
    id<MTLComputeCommandEncoder> enc,
    id<MTLTexture> outputTexture) {
  MTLSize tg = {16, 16, 1};
  MTLSize grid = {
      (NSUInteger)(seed_w_ + 15) / 16, (NSUInteger)(seed_h_ + 15) / 16, 1};

  [enc setComputePipelineState:bilinearUpScalePipeline_];
  [enc setTexture:scaledTexture_ atIndex:0];
  [enc setTexture:luminosityTexture_ atIndex:1];
  [enc setBuffer:bilinearParamsBuffer_ offset:0 atIndex:0];
  [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];

  [enc setComputePipelineState:convolutionXPipeline_];
  [enc setTexture:seedConvWorkTexture_ atIndex:0];
  [enc setTexture:scaledTexture_ atIndex:1];
  [enc setBuffer:seedConvWeightsBuffer_ offset:0 atIndex:0];
  [enc setBuffer:seedConvParamsBuffer_ offset:0 atIndex:1];
  [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];

  [enc setComputePipelineState:convolutionYPipeline_];
  [enc setTexture:outputTexture atIndex:0];
  [enc setTexture:seedConvWorkTexture_ atIndex:1];
  [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
}

void SiftMetalExtractorImpl::EncodeOctave(id<MTLComputeCommandEncoder> enc,
                                          Octave& oct,
                                          id<MTLTexture> inputTexture) {
  int w = oct.width;
  int h = oct.height;

  if (inputTexture) {
    [enc setComputePipelineState:nearestNeighborDownScalePipeline_];
    [enc setTexture:oct.gaussianTextures atIndex:0];
    [enc setTexture:inputTexture atIndex:1];
    [enc setBuffer:oct.downscaleParamsBuffer offset:0 atIndex:0];
    MTLSize tg = {16, 16, 1};
    MTLSize grid = {(NSUInteger)(w + 15) / 16, (NSUInteger)(h + 15) / 16, 1};
    [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
  }

  EncodeGaussianSeries(enc, oct);
  EncodeDifferences(enc, oct);
  EncodeExtrema(enc, oct);
}

void SiftMetalExtractorImpl::EncodeGaussianSeries(
    id<MTLComputeCommandEncoder> enc,
    Octave& oct) {
  int w = oct.width;
  int h = oct.height;
  MTLSize tg = {16, 16, 1};
  constexpr NSUInteger kBlock = 16 * CONVOLUTION_OUTPUTS_PER_THREAD;
  MTLSize gridX = {
      ((NSUInteger)w + kBlock - 1) / kBlock, (NSUInteger)(h + 15) / 16, 1};
  MTLSize gridY = {
      (NSUInteger)(w + 15) / 16, ((NSUInteger)h + kBlock - 1) / kBlock, 1};

  for (auto& pair : oct.convPairs) {
    [enc setComputePipelineState:convolutionSeriesXPipeline_];
    [enc setTexture:oct.convWorkTexture atIndex:0];
    [enc setTexture:oct.gaussianTextures atIndex:1];
    [enc setBuffer:pair.paramsX offset:0 atIndex:0];
    [enc dispatchThreadgroups:gridX threadsPerThreadgroup:tg];

    [enc setComputePipelineState:convolutionSeriesYPipeline_];
    [enc setTexture:oct.gaussianTextures atIndex:0];
    [enc setTexture:oct.convWorkTexture atIndex:1];
    [enc setBuffer:pair.paramsY offset:0 atIndex:0];
    [enc dispatchThreadgroups:gridY threadsPerThreadgroup:tg];
  }
}

void SiftMetalExtractorImpl::EncodeDifferences(id<MTLComputeCommandEncoder> enc,
                                               Octave& oct) {
  int w = oct.width;
  int h = oct.height;
  int numDiff = oct.num_scales + 2;

  [enc setComputePipelineState:subtractPipeline_];
  [enc setTexture:oct.differenceTextures atIndex:0];
  [enc setTexture:oct.gaussianTextures atIndex:1];
  MTLSize tg = {16, 16, 1};
  MTLSize grid = {(NSUInteger)(w + 15) / 16,
                  (NSUInteger)(h + 15) / 16,
                  (NSUInteger)numDiff};
  [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
}

void SiftMetalExtractorImpl::EncodeExtrema(id<MTLComputeCommandEncoder> enc,
                                           Octave& oct) {
  int w = oct.width;
  int h = oct.height;
  int numDiff = oct.num_scales + 2;

  auto* idx = static_cast<uint32_t*>(oct.extremaIndexBuffer.contents);
  *idx = 0;

  [enc setComputePipelineState:siftExtremaListPipeline_];
  [enc setBuffer:oct.extremaOutputBuffer offset:0 atIndex:0];
  [enc setBuffer:oct.extremaIndexBuffer offset:0 atIndex:1];
  [enc setBuffer:oct.extremaParamsBuffer offset:0 atIndex:2];
  [enc setTexture:oct.differenceTextures atIndex:0];

  const NSUInteger maxThreads =
      siftExtremaListPipeline_.maxTotalThreadsPerThreadgroup;
  const NSUInteger tgWidth = std::min<NSUInteger>(
      siftExtremaListPipeline_.threadExecutionWidth, maxThreads);
  const NSUInteger tgHeight =
      std::max<NSUInteger>(std::min<NSUInteger>(8, maxThreads / tgWidth), 1);
  MTLSize tg = {tgWidth, tgHeight, 1};
  MTLSize gridSize = {(NSUInteger)(w - 2),
                      (NSUInteger)(h - 2),
                      (NSUInteger)(numDiff - 2)};
  [enc dispatchThreads:gridSize threadsPerThreadgroup:tg];
}

int SiftMetalExtractorImpl::ReadExtremaCount(Octave& oct) {
  auto* idx = static_cast<uint32_t*>(oct.extremaIndexBuffer.contents);
  const uint32_t count = *idx;
  *idx = 0;
  last_status_.capacity.detected_extrema += static_cast<int64_t>(count);
  const uint32_t cap = static_cast<uint32_t>(extrema_capacity_);
  if (count > cap) {
    last_status_.capacity.dropped_extrema += static_cast<int64_t>(count - cap);
  }
  return static_cast<int>(std::min<uint32_t>(count, cap));
}

void SiftMetalExtractorImpl::EncodeInterpolateKeypoints(
    id<MTLComputeCommandEncoder> enc,
    Octave& oct,
    int extremaCount) {
  static_assert(sizeof(SIFTExtremaResult) ==
                    sizeof(SIFTInterpolateInputKeypoint),
                "Extrema/interpolate keypoint ABI mismatch");
  static_assert(offsetof(SIFTExtremaResult, x) ==
                        offsetof(SIFTInterpolateInputKeypoint, x) &&
                    offsetof(SIFTExtremaResult, y) ==
                        offsetof(SIFTInterpolateInputKeypoint, y) &&
                    offsetof(SIFTExtremaResult, scale) ==
                        offsetof(SIFTInterpolateInputKeypoint, scale),
                "Extrema/interpolate keypoint field offset mismatch");

  auto* params = static_cast<SIFTInterpolateParameters*>(
      oct.interpolateParamsBuffer.contents);
  params->dogThreshold = options_.peak_threshold;
  params->maxIterations = 5;
  params->maxOffset = 0.6f;
  params->width = static_cast<int32_t>(oct.width);
  params->height = static_cast<int32_t>(oct.height);
  params->octaveDelta = oct.delta;
  params->edgeThreshold = options_.edge_threshold;
  params->numberOfScales = static_cast<int32_t>(oct.num_scales);

  [enc setComputePipelineState:siftInterpolatePipeline_];
  [enc setBuffer:oct.interpolateOutputBuffer offset:0 atIndex:0];
  [enc setBuffer:oct.extremaOutputBuffer offset:0 atIndex:1];
  [enc setBuffer:oct.interpolateParamsBuffer offset:0 atIndex:2];
  [enc setTexture:oct.differenceTextures atIndex:0];

  NSUInteger maxThreads =
      siftInterpolatePipeline_.maxTotalThreadsPerThreadgroup;
  MTLSize tg = {maxThreads, 1, 1};
  MTLSize gridSize = {(NSUInteger)extremaCount, 1, 1};
  [enc dispatchThreads:gridSize threadsPerThreadgroup:tg];
}

void SiftMetalExtractorImpl::ReadInterpolatedKeypoints(
    Octave& oct,
    int extremaCount,
    std::vector<DetectedKeypoint>* keypoints) {
  keypoints->clear();
  auto* interpOut = static_cast<SIFTInterpolateOutputKeypoint*>(
      oct.interpolateOutputBuffer.contents);
  const float sigmaRatio = oct.sigmas[1] / oct.sigmas[0];

  for (int k = 0; k < extremaCount; ++k) {
    auto& p = interpOut[k];
    if (!p.converged) {
      continue;
    }
    if (p.scale < 0 || p.scale >= static_cast<int32_t>(oct.sigmas.size()) ||
        !std::isfinite(p.absoluteX) || !std::isfinite(p.absoluteY) ||
        !std::isfinite(p.subScale)) {
      continue;
    }

    DetectedKeypoint detected;
    detected.keypoint.x = p.absoluteX;
    detected.keypoint.y = p.absoluteY;
    detected.keypoint.sigma =
        oct.sigmas[p.scale] * std::pow(sigmaRatio, p.subScale);
    if (!std::isfinite(detected.keypoint.sigma) ||
        detected.keypoint.sigma <= 0.0f) {
      continue;
    }
    detected.keypoint.orientation = 0;
    detected.scale = p.scale;
    detected.sub_scale = p.subScale;
    keypoints->push_back(detected);
  }
}

int SiftMetalExtractorImpl::PrepareOrientationInputs(
    Octave& oct,
    const std::vector<DetectedKeypoint>& keypoints) {
  float delta = oct.delta;
  float lambda = 1.5f;
  float orientThreshold = 0.8f;

  auto* params = static_cast<SIFTOrientationParameters*>(
      oct.orientationParamsBuffer.contents);
  params->delta = delta;
  params->lambda = lambda;
  params->orientationThreshold = orientThreshold;
  params->width = static_cast<int32_t>(oct.width);
  params->height = static_cast<int32_t>(oct.height);

  auto* orientIn = static_cast<SIFTOrientationKeypoint*>(
      oct.orientationInputBuffer.contents);

  int validCount = 0;
  const int num_keypoints = static_cast<int>(keypoints.size());
  for (int k = 0; k < num_keypoints && validCount < keypoint_capacity_; ++k) {
    const auto& detected = keypoints[k];
    const auto& kp = detected.keypoint;
    const int x = static_cast<int>(std::round(kp.x / delta));
    const int y = static_cast<int>(std::round(kp.y / delta));
    if (x < 1 || y < 1 || x >= oct.width - 1 || y >= oct.height - 1) {
      continue;
    }

    orientIn[validCount].index = static_cast<int32_t>(k);
    orientIn[validCount].absoluteX = kp.x;
    orientIn[validCount].absoluteY = kp.y;
    orientIn[validCount].scale = static_cast<int32_t>(detected.scale);
    orientIn[validCount].sigma = kp.sigma;
    ++validCount;
  }
  if (num_keypoints > keypoint_capacity_) {
    last_status_.capacity.dropped_orientations +=
        static_cast<int64_t>(num_keypoints - keypoint_capacity_);
  }
  return validCount;
}

void SiftMetalExtractorImpl::EncodeOrientations(
    id<MTLComputeCommandEncoder> enc,
    Octave& oct,
    int count) {
  [enc setComputePipelineState:siftOrientationPipeline_];
  [enc setBuffer:oct.orientationOutputBuffer offset:0 atIndex:0];
  [enc setBuffer:oct.orientationInputBuffer offset:0 atIndex:1];
  [enc setBuffer:oct.orientationParamsBuffer offset:0 atIndex:2];
  [enc setTexture:oct.gaussianTextures atIndex:0];

  MTLSize tg = {SIFT_ORIENTATION_THREADS, 1, 1};
  MTLSize grid = {(NSUInteger)count, 1, 1};
  [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
}

void SiftMetalExtractorImpl::ReadOrientations(
    Octave& oct,
    int validCount,
    const std::vector<DetectedKeypoint>& keypoints,
    std::vector<std::pair<int, float>>* oriented) {
  oriented->clear();
  auto* orientOut = static_cast<SIFTOrientationResult*>(
      oct.orientationOutputBuffer.contents);
  for (int k = 0; k < validCount; ++k) {
    auto& res = orientOut[k];
    int kpIdx = static_cast<int>(res.keypoint);
    if (kpIdx < 0 || kpIdx >= static_cast<int>(keypoints.size())) {
      continue;
    }
    int count = static_cast<int>(res.count);
    int maxOrient = options_.upright ? 1 : options_.max_num_orientations;
    count = std::min(
        {std::max(count, 0), maxOrient, SIFT_ORIENTATION_HISTOGRAM_BINS});
    float* oris = reinterpret_cast<float*>(&res.orientations);
    for (int i = 0; i < count; ++i) {
      float theta = options_.upright ? 0.0f : oris[i];
      if (!std::isfinite(theta)) {
        continue;
      }
      oriented->emplace_back(kpIdx, theta);
    }
  }
}

int SiftMetalExtractorImpl::PrepareDescriptorInputs(
    Octave& oct,
    const std::vector<DetectedKeypoint>& keypoints,
    const std::vector<std::pair<int, float>>& oriented) {
  const int oriented_count = static_cast<int>(oriented.size());
  const int count = std::min(oriented_count, descriptor_capacity_);
  if (oriented_count > descriptor_capacity_) {
    last_status_.capacity.dropped_descriptors +=
        static_cast<int64_t>(oriented_count - descriptor_capacity_);
  }
  if (count == 0) {
    return 0;
  }

  auto* params = static_cast<SIFTDescriptorParameters*>(
      oct.descriptorParamsBuffer.contents);
  params->delta = oct.delta;
  params->scalesPerOctave = static_cast<int32_t>(oct.num_scales);
  params->width = static_cast<int32_t>(oct.width);
  params->height = static_cast<int32_t>(oct.height);

  auto* descIn =
      static_cast<SIFTDescriptorInput*>(oct.descriptorInputBuffer.contents);
  for (int i = 0; i < count; ++i) {
    int kpIdx = oriented[i].first;
    float theta = oriented[i].second;
    const auto& detected = keypoints[kpIdx];
    const auto& kp = detected.keypoint;

    descIn[i].keypoint = static_cast<int32_t>(kpIdx);
    descIn[i].absoluteX = kp.x;
    descIn[i].absoluteY = kp.y;
    descIn[i].scale = static_cast<int32_t>(detected.scale);
    descIn[i].subScale = detected.sub_scale;
    descIn[i].theta = theta;
  }
  return count;
}

void SiftMetalExtractorImpl::EncodeDescriptors(id<MTLComputeCommandEncoder> enc,
                                               Octave& oct,
                                               int count) {
  [enc setComputePipelineState:siftDescriptorsPipeline_];
  [enc setBuffer:oct.descriptorOutputBuffer offset:0 atIndex:0];
  [enc setBuffer:oct.descriptorInputBuffer offset:0 atIndex:1];
  [enc setBuffer:oct.descriptorParamsBuffer offset:0 atIndex:2];
  [enc setTexture:oct.gaussianTextures atIndex:0];

  MTLSize tg = {SIFT_DESCRIPTOR_THREADS, 1, 1};
  MTLSize grid = {(NSUInteger)count, 1, 1};
  [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
}

void SiftMetalExtractorImpl::ReadDescriptors(
    Octave& oct,
    int count,
    const std::vector<DetectedKeypoint>& keypoints,
    const std::vector<std::pair<int, float>>& oriented,
    ExtractResult* result) {
  auto* descOut =
      static_cast<SIFTDescriptorResult*>(oct.descriptorOutputBuffer.contents);
  for (int i = 0; i < count; ++i) {
    auto& dr = descOut[i];
    if (!dr.valid) {
      continue;
    }

    int kpIdx = oriented[i].first;
    if (kpIdx < 0 || kpIdx >= static_cast<int>(keypoints.size()) ||
        dr.keypoint != kpIdx || !std::isfinite(dr.theta)) {
      continue;
    }

    bool valid_descriptor = true;
    for (int j = 0; j < 128; ++j) {
      if (!std::isfinite(dr.features[j]) || dr.features[j] < 0.0f) {
        valid_descriptor = false;
        break;
      }
    }
    if (!valid_descriptor) {
      continue;
    }

    const auto& kp = keypoints[kpIdx].keypoint;

    Keypoint finalKp;
    finalKp.x = kp.x + 0.5f;
    finalKp.y = kp.y + 0.5f;
    finalKp.sigma = kp.sigma;
    finalKp.orientation = dr.theta;
    result->keypoints.push_back(finalKp);

    result->descriptors.insert(
        result->descriptors.end(), dr.features, dr.features + 128);
  }
}

// ===========================================================================
// Public API
// ===========================================================================

SiftMetalExtractor::SiftMetalExtractor()
    : impl_(std::make_unique<SiftMetalExtractorImpl>()) {}

SiftMetalExtractor::~SiftMetalExtractor() = default;

bool SiftMetalExtractor::Init(const Options& options,
                              int max_image_width,
                              int max_image_height) {
  @autoreleasepool {
    return impl_->Init(options, max_image_width, max_image_height);
  }
}

bool SiftMetalExtractor::Extract(const uint8_t* data,
                                 int width,
                                 int height,
                                 ExtractResult* result) {
  @autoreleasepool {
    return impl_->Extract(data, width, height, result);
  }
}

const StatusReport& SiftMetalExtractor::LastStatus() const {
  return impl_->LastStatus();
}

}  // namespace sift_metal
