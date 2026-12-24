cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "audio_pcm.cpp"
  "computer_use.cpp"
  "flutter_window.cpp"
  "host_audio.cpp"
  "host_clipboard.cpp"
  "host_dialogs.cpp"
  "host_drop.cpp"
  "host_hotkey.cpp"
  "host_media.cpp"
  "host_speech.cpp"
  "main.cpp"
  "quick_ask_window.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "win_vsync_fix.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "runner.rc"
  "runner.exe.manifest"
)

# Native C++ unit tests for WAV parsing, PCM/float resampling, and dictation state machine.
# Built and executed automatically on every Windows runner build without entering the release bundle.
add_executable(bistre_audio_tests
  "audio_pcm.cpp"
  "audio_pcm_test.cpp"
)
apply_standard_settings(bistre_audio_tests)
target_compile_definitions(bistre_audio_tests PRIVATE "NOMINMAX")
add_custom_command(TARGET bistre_audio_tests POST_BUILD
  COMMAND $<TARGET_FILE:bistre_audio_tests>
  COMMENT "Running native Windows audio and dictation unit tests"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib" "ole32.lib" "shell32.lib" "advapi32.lib" "winmm.lib" "sapi.lib" "mfplat.lib" "mfuuid.lib" "oleaut32.lib")
if(MSVC)
  # Restrict static OS DLL lookup strictly to the application directory and System32:
  # 0x0A00 = LOAD_LIBRARY_SEARCH_APPLICATION_DIR (0x200) | LOAD_LIBRARY_SEARCH_SYSTEM32 (0x800).
  target_link_options(${BINARY_NAME} PRIVATE "/DEPENDENTLOADFLAG:0x0A00")
endif()
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble bistre_audio_tests)
