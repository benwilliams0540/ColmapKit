# Copyright (c), ETH Zurich and UNC Chapel Hill.
# All rights reserved.

set(FOLDER_NAME "colmapkit")

set(COLMAPKIT_PUBLIC_HEADER "${CMAKE_CURRENT_SOURCE_DIR}/colmapkit.h")
set(COLMAPKIT_SOURCE_REVISION "" CACHE STRING
    "Exact source identity embedded in ColmapKit runtime evidence")
set(COLMAPKIT_RELEASE_VERSION "0.3.0-dev" CACHE STRING
    "ColmapKit package release identity embedded in the public ABI")
set(COLMAPKIT_FRAMEWORK_VERSION "0.3.0" CACHE STRING
    "Numeric Apple framework marketing version")
set(COLMAPKIT_FRAMEWORK_BUILD_VERSION "1" CACHE STRING
    "Numeric Apple framework build version")
set(COLMAPKIT_PUBLIC_LINK_LIBS
    colmap_controllers
    colmap_exe
    colmap_feature
    colmap_scene
    colmap_sensor
    colmap_sfm
    colmap_util
)
set(COLMAPKIT_PRIVATE_LINK_LIBS
    Boost::boost
    JPEG::JPEG
)

COLMAP_ADD_LIBRARY(
    NAME colmap_colmapkit
    SRCS
        colmapkit.h colmapkit.cc colmapkit_v2.cc frame_feature_extraction.cc
        frame_feature_extraction_internal.h frame_feature_import.cc
        model_postprocessing.cc named_values.h named_values.cc
        rough_pose_seed.h rough_pose_seed.cc
    PUBLIC_LINK_LIBS
        ${COLMAPKIT_PUBLIC_LINK_LIBS}
    PRIVATE_LINK_LIBS
        ${COLMAPKIT_PRIVATE_LINK_LIBS}
)
target_compile_definitions(colmap_colmapkit PRIVATE
    COLMAPKIT_BUILDING_LIBRARY
    COLMAPKIT_SOURCE_REVISION="${COLMAPKIT_SOURCE_REVISION}"
    COLMAPKIT_RELEASE_VERSION="${COLMAPKIT_RELEASE_VERSION}"
)

if(COLMAPKIT_FRAMEWORK_ENABLED)
    if(NOT APPLE)
        message(FATAL_ERROR "COLMAPKIT_FRAMEWORK_ENABLED requires an Apple platform")
    endif()

    add_library(ColmapKit SHARED
        colmapkit.cc
        colmapkit_v2.cc
        frame_feature_extraction.cc
        frame_feature_import.cc
        model_postprocessing.cc
        named_values.cc
        rough_pose_seed.cc
        ${COLMAPKIT_PUBLIC_HEADER}
    )
    set_target_properties(ColmapKit PROPERTIES
        FRAMEWORK TRUE
        FRAMEWORK_VERSION A
        MACOSX_FRAMEWORK_IDENTIFIER org.colmap.ColmapKit
        MACOSX_FRAMEWORK_BUNDLE_NAME ColmapKit
        MACOSX_FRAMEWORK_BUNDLE_VERSION "${COLMAPKIT_FRAMEWORK_BUILD_VERSION}"
        MACOSX_FRAMEWORK_SHORT_VERSION_STRING "${COLMAPKIT_FRAMEWORK_VERSION}"
        OUTPUT_NAME ColmapKit
        PUBLIC_HEADER "${COLMAPKIT_PUBLIC_HEADER}"
        FOLDER ${COLMAP_TARGETS_ROOT_FOLDER}/${FOLDER_NAME}
    )
    target_compile_definitions(ColmapKit PRIVATE
        COLMAPKIT_BUILDING_LIBRARY
        COLMAPKIT_SOURCE_REVISION="${COLMAPKIT_SOURCE_REVISION}"
        COLMAPKIT_RELEASE_VERSION="${COLMAPKIT_RELEASE_VERSION}"
        ${COLMAP_COMPILE_DEFINITIONS}
    )
    target_include_directories(ColmapKit PUBLIC
        $<BUILD_INTERFACE:${CMAKE_SOURCE_DIR}/src>
        $<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>
    )
    target_link_libraries(ColmapKit PRIVATE
        ${COLMAPKIT_PUBLIC_LINK_LIBS}
        ${COLMAPKIT_PRIVATE_LINK_LIBS}
    )
    if(SIFT_METAL_ENABLED)
        # sift.metallib is embedded offline into colmap_sift_metal; no sidecar
        # Resources/sift.metallib file is packaged in ColmapKit.framework.
        add_dependencies(ColmapKit colmap_sift_metal_metallib)
    endif()
    add_custom_command(TARGET ColmapKit POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E make_directory
            "$<TARGET_BUNDLE_DIR:ColmapKit>/Modules"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_SOURCE_DIR}/module.modulemap"
            "$<TARGET_BUNDLE_DIR:ColmapKit>/Modules/module.modulemap"
    )
    install(TARGETS ColmapKit
        FRAMEWORK DESTINATION ${CMAKE_INSTALL_LIBDIR}
    )
endif()

COLMAP_ADD_EXECUTABLE(
    NAME colmapkit_sparse_reconstruct
    SRCS
        sparse_reconstruct.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_EXECUTABLE(
    NAME colmapkit_v2_fixture_runner
    SRCS
        v2_fixture_runner.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_EXECUTABLE(
    NAME colmapkit_tracked_capture_runner
    SRCS
        tracked_capture_runner.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_TEST(
    NAME model_postprocessing_test
    SRCS
        model_postprocessing_test.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_TEST(
    NAME named_values_test
    SRCS
        named_values_test.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_TEST(
    NAME rough_pose_seed_test
    SRCS
        rough_pose_seed_test.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_TEST(
    NAME sparse_reconstruction_inputs_test
    SRCS
        sparse_reconstruction_inputs_test.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_TEST(
    NAME sparse_reconstruction_progress_test
    SRCS
        sparse_reconstruction_progress_test.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_TEST(
    NAME colmapkit_v2_test
    SRCS
        colmapkit_v2_test.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_TEST(
    NAME frame_feature_extraction_test
    SRCS
        frame_feature_extraction_test.cc
    LINK_LIBS
        colmap_colmapkit
)

COLMAP_ADD_TEST(
    NAME frame_feature_import_test
    SRCS
        frame_feature_import_test.cc
    LINK_LIBS
        colmap_colmapkit
)
