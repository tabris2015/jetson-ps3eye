# SPDX-License-Identifier: MIT
cmake_minimum_required(VERSION 3.16)
project(ps3eye_examples CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

add_executable(capture_demo capture_demo.cpp)
target_include_directories(capture_demo PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_compile_options(capture_demo PRIVATE -Wall -Wextra)

# OpenCV is optional: capture is pure V4L2. Without it you still get frames,
# timing, bandwidth and CPU; --flow and --save need it.
#
# Use CMake rather than pkg-config here. On JetPack, opencv4.pc declares
# prefix=/usr/local, which does not exist — pkg-config builds fail with
# "fatal error: opencv2/core.hpp: No such file or directory". OpenCVConfig.cmake
# derives its paths from its own location and resolves correctly.
find_package(OpenCV QUIET COMPONENTS core imgproc imgcodecs video features2d)
if(OpenCV_FOUND)
  message(STATUS "OpenCV ${OpenCV_VERSION} found (${OpenCV_INSTALL_PATH}) — building with OpenCV helpers")
  target_compile_definitions(capture_demo PRIVATE PS3EYE_WITH_OPENCV)
  target_link_libraries(capture_demo PRIVATE ${OpenCV_LIBS})
  target_include_directories(capture_demo PRIVATE ${OpenCV_INCLUDE_DIRS})
else()
  message(STATUS "OpenCV not found — building capture-only (no --flow / --save)")
endif()
