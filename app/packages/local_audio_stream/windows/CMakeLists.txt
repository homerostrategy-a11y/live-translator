cmake_minimum_required(VERSION 3.10)

set(PROJECT_NAME "local_audio_stream")
project(${PROJECT_NAME} LANGUAGES CXX)

add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../src" "${CMAKE_CURRENT_BINARY_DIR}/shared")

set(local_audio_stream_bundled_libraries
  $<TARGET_FILE:local_audio_stream>
  PARENT_SCOPE
)
