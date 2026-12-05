cmake_minimum_required(VERSION 3.20)
project(LegatoMeetingLoopback LANGUAGES CXX)

add_subdirectory("${LIBASPL_SOURCE_DIR}" libASPL EXCLUDE_FROM_ALL)

add_library(LegatoMeetingLoopback MODULE Loopback.cpp)
option(LEGATO_LOOPBACK_DIAGNOSTICS "Count HAL frames for a synthetic routing investigation" OFF)
target_compile_definitions(LegatoMeetingLoopback PRIVATE
  LEGATO_LOOPBACK_DIAGNOSTICS=$<BOOL:${LEGATO_LOOPBACK_DIAGNOSTICS}>
)
target_include_directories(LegatoMeetingLoopback PRIVATE "../../Sources/LegatoAudioBridge/include")
target_compile_features(LegatoMeetingLoopback PRIVATE cxx_std_17)
target_link_libraries(LegatoMeetingLoopback PRIVATE libASPL "-framework CoreAudio")
set_target_properties(LegatoMeetingLoopback PROPERTIES
  BUNDLE TRUE
  BUNDLE_EXTENSION driver
  LIBRARY_OUTPUT_DIRECTORY "${LEGATO_DRIVER_OUTPUT}"
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist"
  PREFIX ""
  SUFFIX ""
)

add_custom_command(TARGET LegatoMeetingLoopback POST_BUILD
  COMMAND "${CMAKE_COMMAND}" -E make_directory
    "$<TARGET_BUNDLE_DIR:LegatoMeetingLoopback>/Contents/Resources"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    "${LIBASPL_SOURCE_DIR}/LICENSE"
    "$<TARGET_BUNDLE_DIR:LegatoMeetingLoopback>/Contents/Resources/libASPL-LICENSE.txt"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    "${LIBASPL_SOURCE_DIR}/LICENSE.apple2012"
    "${LIBASPL_SOURCE_DIR}/LICENSE.apple2020"
    "$<TARGET_BUNDLE_DIR:LegatoMeetingLoopback>/Contents/Resources"
  VERBATIM
)
