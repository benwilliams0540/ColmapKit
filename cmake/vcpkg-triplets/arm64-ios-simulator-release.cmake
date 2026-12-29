set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)

set(VCPKG_CMAKE_SYSTEM_NAME iOS)
set(VCPKG_OSX_ARCHITECTURES arm64)
set(VCPKG_OSX_SYSROOT iphonesimulator)
set(VCPKG_OSX_DEPLOYMENT_TARGET 18.0)

set(VCPKG_BUILD_TYPE release)

# Assertions and log lines name their source file. Leave out the folder of the
# machine that built it.
set(VCPKG_C_FLAGS "-ffile-prefix-map=${CURRENT_BUILDTREES_DIR}/= -ffile-prefix-map=${CURRENT_INSTALLED_DIR}/=")
set(VCPKG_CXX_FLAGS "${VCPKG_C_FLAGS}")
