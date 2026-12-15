cmake_minimum_required(VERSION 3.10)

project(local_audio_stream_library VERSION 1.0.0 LANGUAGES CXX)

add_library(local_audio_stream SHARED
  "local_audio_stream.cc"
)

set_target_properties(local_audio_stream PROPERTIES
  PUBLIC_HEADER local_audio_stream.h
  OUTPUT_NAME "local_audio_stream"
)

target_compile_definitions(local_audio_stream PUBLIC DART_SHARED_LIB)

if (WIN32)
  target_link_libraries(local_audio_stream PRIVATE ole32)
  target_compile_definitions(local_audio_stream PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN)
endif()

if (ANDROID)
  # Support Android 15/16+ 16 KB page size.
  target_link_options(local_audio_stream PRIVATE "-Wl,-z,max-page-size=16384")
endif()
