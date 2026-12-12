cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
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
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# The app requires administrator for the VPN TUN interface. CMake's
# default /MANIFESTUAC is asInvoker, so we embed our own manifest
# post-build with mt.exe (requireAdministrator) — one UAC prompt per
# app launch, no prompts afterwards.
file(GLOB _hashvpn_mt "C:/Program Files (x86)/Windows Kits/10/bin/*/x64/mt.exe")
if(_hashvpn_mt)
  list(SORT _hashvpn_mt)
  list(GET _hashvpn_mt -1 HASHVPN_MT_EXE)
  add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND "${HASHVPN_MT_EXE}" -manifest "${CMAKE_CURRENT_SOURCE_DIR}/runner.exe.manifest"
            -outputresource:$<TARGET_FILE:${BINARY_NAME}>;#1
    COMMENT "Embedding manifest (requireAdministrator)"
    VERBATIM)
endif()

# === HashVPN Rust core ===
# Build the hashvpn-ffi cdylib with cargo and copy hashvpn_ffi.dll next
# to the executable so DynamicLibrary.open('hashvpn_ffi.dll') resolves.
# Requires `cargo` on PATH. Debug->dev profile, Profile/Release->release.
set(HASHVPN_RUST_MANIFEST "${CMAKE_CURRENT_SOURCE_DIR}/../../../../core/rust/Cargo.toml")
set(HASHVPN_RUST_PROFILE "$<IF:$<CONFIG:Debug>,dev,release>")
set(HASHVPN_RUST_DLL_DIR "$<IF:$<CONFIG:Debug>,${CMAKE_CURRENT_SOURCE_DIR}/../../../../core/rust/target/debug,${CMAKE_CURRENT_SOURCE_DIR}/../../../../core/rust/target/release>")

add_custom_target(hashvpn_rust_core ALL
  COMMAND cargo build --manifest-path "${HASHVPN_RUST_MANIFEST}"
          -p hashvpn-ffi -p hashvpn-core --profile ${HASHVPN_RUST_PROFILE}
  COMMENT "Building hashvpn-ffi + hashvpn-tun (Rust core)"
  VERBATIM)

add_dependencies(${BINARY_NAME} hashvpn_rust_core)

add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
    "${HASHVPN_RUST_DLL_DIR}/hashvpn_ffi.dll"
    "$<TARGET_FILE_DIR:${BINARY_NAME}>"
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
    "${HASHVPN_RUST_DLL_DIR}/hashvpn-tun.exe"
    "$<TARGET_FILE_DIR:${BINARY_NAME}>"
  COMMENT "Copying hashvpn_ffi.dll + hashvpn-tun.exe next to ${BINARY_NAME}.exe"
  VERBATIM)
