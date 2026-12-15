cmake_minimum_required(VERSION 3.16)
project(local_audio_stream_tests LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)

add_executable(mixer_prop_test mixer_prop_test.cc)
if (WIN32)
  target_link_libraries(mixer_prop_test PRIVATE ole32)
  target_compile_definitions(mixer_prop_test PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN)
endif()
