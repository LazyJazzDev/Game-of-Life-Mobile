cmake_minimum_required(VERSION 3.25)
project(GameOfLife LANGUAGES C CXX OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
# Retain symbols in optimized device archives for App Store crash reports.
# Set this before adding engine dependencies so their frames are symbolicated too.
if(CMAKE_GENERATOR STREQUAL "Xcode")
  set(CMAKE_XCODE_ATTRIBUTE_GCC_GENERATE_DEBUGGING_SYMBOLS YES)
  set(CMAKE_XCODE_ATTRIBUTE_DEBUG_INFORMATION_FORMAT "dwarf-with-dsym")
  foreach(language C CXX OBJCXX)
    string(APPEND CMAKE_${language}_FLAGS_RELEASE " -g")
  endforeach()
endif()
option(GOL_PREPARE "Build the macOS shader preparation tool (requires Slang and SPIRV-Cross)" OFF)
option(GOL_AGENT_DIAGNOSTICS "Enable isolated physical-device Agent diagnostics" OFF)
option(GOL_APP "Build the SwiftUI application" ON)
set(GOL_HEADERS "" CACHE PATH "Portable dependency headers (vcpkg installed/<triplet>/include)")
set(GAME_OF_LIFE_RESOURCES "${CMAKE_CURRENT_SOURCE_DIR}/../out/ios/GameResources" CACHE PATH
  "Prepared app resources (prepare_resources.py)")
if(NOT APPLE)
  message(FATAL_ERROR "The iOS app requires an Apple SDK")
endif()
if(GOL_PREPARE AND CMAKE_SYSTEM_NAME STREQUAL "iOS")
  message(FATAL_ERROR "Run shader preparation on macOS")
endif()
get_filename_component(LONGMARCH_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../LongMarch" ABSOLUTE)
set(ROOT "${LONGMARCH_ROOT}")
include("${CMAKE_CURRENT_SOURCE_DIR}/../mobile/Dependencies.cmake")
if(NOT GOL_HEADERS)
  set(GOL_HEADERS "${LONGMARCH_MOBILE_HEADERS}")
endif()
if(NOT EXISTS "${GOL_HEADERS}/fmt/format.h" OR NOT EXISTS "${GOL_HEADERS}/eigen3/Eigen/Core")
  message(FATAL_ERROR "Set GOL_HEADERS to headers installed using mobile/vcpkg.json")
endif()
find_package(Python3 REQUIRED COMPONENTS Interpreter)

set(GOL_SOURCE "${GOL_ROOT}/game")
set(LONGMARCH_OFFLINE_SHADERS ON)
if(GOL_PREPARE)
  set(LONGMARCH_OFFLINE_SHADERS OFF)
  list(APPEND CMAKE_PREFIX_PATH ${_mobile_prefixes})
endif()
add_subdirectory("${LONGMARCH_ROOT}/cmake/mobile" longmarch-mobile)
add_library(gol_engine STATIC "${GOL_SOURCE}/game_of_life_lib/game_of_life_lib.cpp")
target_link_libraries(gol_engine PUBLIC LongMarch::Mobile)
target_include_directories(gol_engine PUBLIC "${GOL_ROOT}" "${CMAKE_CURRENT_SOURCE_DIR}" "${GOL_HEADERS}/stb" "${metal_cpp_SOURCE_DIR}")
target_compile_definitions(gol_engine PUBLIC NDEBUG LONGMARCH_HEADLESS)

# The desktop Game of Life UI (geometry, controls, animation and its Slang) for a native host.
file(GLOB_RECURSE gol_sources CONFIGURE_DEPENDS "${GOL_SOURCE}/*.cpp")
list(FILTER gol_sources EXCLUDE REGEX "/main\\.cpp$|/game_of_life_lib/")
add_library(gol_ui STATIC ${gol_sources})
target_link_libraries(gol_ui PUBLIC gol_engine freetype z)
target_include_directories(gol_ui PRIVATE "${GOL_SOURCE}" "${GOL_SOURCE}/game_of_life_lib")
target_compile_definitions(gol_ui PRIVATE LONGMARCH_HOSTED_GAMES GLFW_INCLUDE_NONE)
set(gol_generated "${CMAKE_CURRENT_BINARY_DIR}/game_gol")
file(MAKE_DIRECTORY "${gol_generated}")
file(GLOB_RECURSE gol_shaders CONFIGURE_DEPENDS "${GOL_SOURCE}/*.slang")
add_custom_command(OUTPUT "${gol_generated}/built_in_shaders.inl"
  COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/embed_shaders.py"
    "${GOL_SOURCE}" "${gol_generated}/built_in_shaders.inl"
  DEPENDS ${gol_shaders} embed_shaders.py VERBATIM)
target_sources(gol_ui PRIVATE "${gol_generated}/built_in_shaders.inl")
set_source_files_properties("${GOL_SOURCE}/application/application.cpp" PROPERTIES
  INCLUDE_DIRECTORIES "${gol_generated}")

# The window-independent host shared by the app and the host checks.
add_library(gol_host STATIC demos/DemoSession.cpp games/DesktopGameSession.cpp games/image_write.cpp)
target_link_libraries(gol_host PUBLIC gol_ui)
target_include_directories(gol_host PRIVATE "${GOL_SOURCE}/game_of_life_lib" "${GOL_SOURCE}")

if(NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")
  # Host renderer: compiles the shaders (GOL_PREPARE=ON) or replays the cache.
  add_executable(gol_vulkan_shaders ../mobile/prepare_vulkan_shaders.cpp)
  target_link_libraries(gol_vulkan_shaders PRIVATE gol_ui)
  target_include_directories(gol_vulkan_shaders PRIVATE "${GOL_SOURCE}")
  add_executable(gol_check demos/check.cpp)
  target_link_libraries(gol_check PRIVATE gol_host)
  if(GOL_PREPARE)
    add_executable(gol_tiled_check tests/tiled_life_check.cpp)
    target_link_libraries(gol_tiled_check PRIVATE gol_ui)
    target_include_directories(gol_tiled_check PRIVATE "${GOL_SOURCE}")
    add_executable(gol_subgroup_check tests/subgroup_check.cpp)
    target_link_libraries(gol_subgroup_check PRIVATE gol_ui)
  endif()
  add_executable(gol_tiled_storage_check tests/tiled_storage_check.cpp)
  target_link_libraries(gol_tiled_storage_check PRIVATE gol_ui)
  target_include_directories(gol_tiled_storage_check PRIVATE "${GOL_SOURCE}")
  add_executable(gol_agent_templates_check tests/agent_templates_check.cpp)
  target_link_libraries(gol_agent_templates_check PRIVATE gol_host)
  add_executable(gol_agent_check tests/agent_check.cpp)
  target_link_libraries(gol_agent_check PRIVATE gol_host)
  add_executable(gol_games_check tests/games_check.cpp)
  target_link_libraries(gol_games_check PRIVATE gol_host)
  target_include_directories(gol_games_check PRIVATE "${GOL_SOURCE}" "${GOL_SOURCE}/game_of_life_lib")
endif()

if(GOL_APP AND CMAKE_SYSTEM_NAME STREQUAL "iOS")
  if(CMAKE_GENERATOR STREQUAL "Ninja")
    set(swift_target "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}")
    string(TOLOWER "${CMAKE_OSX_SYSROOT}" ios_sysroot_lower)
    if(ios_sysroot_lower MATCHES "simulator")
      string(APPEND swift_target "-simulator")
    endif()
    set(CMAKE_Swift_FLAGS "${CMAKE_Swift_FLAGS} -target ${swift_target}")
  endif()
  enable_language(Swift)
  if(NOT EXISTS "${GAME_OF_LIFE_RESOURCES}/Patterns/library.json")
    message(FATAL_ERROR "Prepare GAME_OF_LIFE_RESOURCES first; see README.md")
  endif()
  set(target GameOfLife)
  set(bundle_id net.lazyjazz.gameoflife)
  set(assets "${CMAKE_CURRENT_SOURCE_DIR}/gol/AppIcon.icon")
  set(strings en.lproj/Localizable.strings zh-Hans.lproj/Localizable.strings
    gol/en.lproj/InfoPlist.strings gol/zh-Hans.lproj/InfoPlist.strings)
  # A root folder literally named Resources makes CFBundle interpret an iOS app
  # as a legacy macOS bundle and overlook its root Info.plist.
  set(bundle_resources "${CMAKE_CURRENT_BINARY_DIR}/${target}-bundle/GameResources")
  file(MAKE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/${target}-bundle")
  file(CREATE_LINK "${GAME_OF_LIFE_RESOURCES}" "${bundle_resources}" SYMBOLIC)
  # User credentials are stored in the device Keychain, never in app resources.
  file(REMOVE "${CMAKE_CURRENT_BINARY_DIR}/AgentCredential.key")
  add_executable(${target} MACOSX_BUNDLE gol/GameOfLifeApp.swift games/GamesView.swift agent/LifeAgent.swift agent/AgentProvider.swift agent/AgentResearch.swift "${CMAKE_CURRENT_SOURCE_DIR}/../mobile/agent-research.js" "${CMAKE_CURRENT_SOURCE_DIR}/../mobile/agent-preview.js" "${CMAKE_CURRENT_SOURCE_DIR}/agent/hashlife" "${CMAKE_CURRENT_SOURCE_DIR}/agent/agent-tools.json"
    demos/DemoBridge.mm demos/DemoBridge.h GameBridge.h RenderQueue.h "${bundle_resources}" "${CMAKE_CURRENT_SOURCE_DIR}/agent/knowledge-sources.json" ${assets} ${strings})
  set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/../mobile/agent-research.js" "${CMAKE_CURRENT_SOURCE_DIR}/../mobile/agent-preview.js" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/agent/hashlife" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/agent/agent-tools.json" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/agent/knowledge-sources.json" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  foreach(language en zh)
    set(prompt_file "${CMAKE_CURRENT_SOURCE_DIR}/agent/agent-system-${language}.txt")
    target_sources(${target} PRIVATE "${prompt_file}")
    set_source_files_properties("${prompt_file}" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  endforeach()
  if(CMAKE_OSX_SYSROOT MATCHES "iphonesimulator")
    set(store_scene "${CMAKE_CURRENT_SOURCE_DIR}/../mobile/store-agent-scene.json")
    target_sources(${target} PRIVATE "${store_scene}")
    set_source_files_properties("${store_scene}" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  endif()
  set_source_files_properties("${bundle_resources}" ${assets} PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  # An Icon Composer icon: layered Liquid Glass on iOS 26, flat renderings before.
  set_source_files_properties(${assets} PROPERTIES XCODE_EXPLICIT_FILE_TYPE folder.iconcomposer.icon)
  foreach(file ${strings})
    get_filename_component(language "${file}" DIRECTORY)
    get_filename_component(language "${language}" NAME)
    # Xcode's copy phase preserves the source .lproj directory itself.
    # Adding it to the destination as well creates zh-Hans.lproj/zh-Hans.lproj.
    if(CMAKE_GENERATOR STREQUAL "Xcode")
      set_source_files_properties(${file} PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
    else()
      set_source_files_properties(${file} PROPERTIES MACOSX_PACKAGE_LOCATION Resources/${language})
    endif()
  endforeach()
  # Folder resources otherwise copy only at configure time; shader preparation can
  # add nested cache files without changing the folder timestamp seen by Ninja.
  set(bundle_copy_dependency)
  if(CMAKE_GENERATOR STREQUAL "Ninja")
    # Serialize with CMake's initial folder copy; both otherwise write the same
    # directory concurrently after reconfiguration.
    set(bundle_copy_dependency "${CMAKE_CURRENT_BINARY_DIR}/${target}.app/GameResources")
  endif()
  add_custom_target(${target}_resources
    COMMAND "${CMAKE_COMMAND}" -E copy_directory "${GAME_OF_LIFE_RESOURCES}" "$<TARGET_BUNDLE_DIR:${target}>/GameResources"
    COMMAND "${CMAKE_COMMAND}" -E rm -rf "$<TARGET_BUNDLE_DIR:${target}>/AgentTemplates" "$<TARGET_BUNDLE_DIR:${target}>/GameResources/AgentTemplates"
    COMMAND "${CMAKE_COMMAND}" -E copy_directory "${CMAKE_CURRENT_SOURCE_DIR}/agent/hashlife" "$<TARGET_BUNDLE_DIR:${target}>/hashlife"
    DEPENDS ${bundle_copy_dependency}
    VERBATIM)
  add_dependencies(${target} ${target}_resources)
  if(GOL_AGENT_DIAGNOSTICS)
    target_compile_options(${target} PRIVATE "$<$<COMPILE_LANGUAGE:Swift>:-D;GOL_AGENT_DIAGNOSTICS>")
    target_compile_definitions(${target} PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:GOL_AGENT_DIAGNOSTICS>")
  endif()
  add_custom_command(TARGET ${target} PRE_BUILD
    COMMAND "${CMAKE_COMMAND}" -E rm -f "$<TARGET_BUNDLE_DIR:${target}>/AgentCredential.key")
  target_link_libraries(${target} PRIVATE gol_host "-framework Security" "-framework SwiftUI" "-framework CoreGraphics" "-framework MetalKit")
  target_compile_options(${target} PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
  set(gol_info_plist "${CMAKE_CURRENT_SOURCE_DIR}/gol/Info.plist")
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${gol_info_plist}")
  if(NOT CMAKE_GENERATOR STREQUAL "Xcode")
    file(READ "${gol_info_plist}" gol_info_text)
    string(REPLACE "$(EXECUTABLE_NAME)" "${target}" gol_info_text "${gol_info_text}")
    string(REPLACE "$(PRODUCT_BUNDLE_IDENTIFIER)" "${bundle_id}" gol_info_text "${gol_info_text}")
    set(gol_info_plist "${CMAKE_CURRENT_BINARY_DIR}/GameOfLife-Info.plist")
    file(WRITE "${gol_info_plist}" "${gol_info_text}")
  endif()
  set_target_properties(${target} PROPERTIES
    MACOSX_BUNDLE_INFO_PLIST "${gol_info_plist}"
    XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${bundle_id}"
    XCODE_ATTRIBUTE_ASSETCATALOG_COMPILER_APPICON_NAME "AppIcon"
    XCODE_ATTRIBUTE_SWIFT_OBJC_BRIDGING_HEADER "${CMAKE_CURRENT_SOURCE_DIR}/GameBridge.h"
    XCODE_ATTRIBUTE_SWIFT_VERSION "5.0"
    XCODE_ATTRIBUTE_GCC_GENERATE_DEBUGGING_SYMBOLS YES
    XCODE_ATTRIBUTE_DEBUG_INFORMATION_FORMAT "dwarf-with-dsym"
    XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
    XCODE_ATTRIBUTE_CODE_SIGN_STYLE Automatic
    XCODE_ATTRIBUTE_ENABLE_USER_SCRIPT_SANDBOXING NO
    # Xcode archives only install the app; CMake skips installation by default.
    XCODE_ATTRIBUTE_SKIP_INSTALL NO
    XCODE_ATTRIBUTE_INSTALL_PATH "$(LOCAL_APPS_DIR)")
  if(CMAKE_GENERATOR STREQUAL "Ninja")
    target_compile_options(${target} PRIVATE "$<$<COMPILE_LANGUAGE:Swift>:-import-objc-header;${CMAKE_CURRENT_SOURCE_DIR}/GameBridge.h>")
    target_link_options(${target} PRIVATE -sdk "${CMAKE_OSX_SYSROOT}")
    set_target_properties(${target} PROPERTIES MACOSX_BUNDLE_GUI_IDENTIFIER "${bundle_id}")
    set(ios_platform iphoneos)
    if(ios_sysroot_lower MATCHES "simulator")
      set(ios_platform iphonesimulator)
    endif()
    add_custom_command(TARGET ${target} POST_BUILD
      COMMAND xcrun actool "${assets}" --compile "$<TARGET_BUNDLE_DIR:${target}>"
        --platform ${ios_platform} --minimum-deployment-target ${CMAKE_OSX_DEPLOYMENT_TARGET}
        --app-icon AppIcon --target-device iphone --target-device ipad
        --output-partial-info-plist "${CMAKE_CURRENT_BINARY_DIR}/${target}-bundle/AppIcon.plist"
      COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/finish_bundle.py"
        "$<TARGET_BUNDLE_DIR:${target}>" "${CMAKE_CURRENT_BINARY_DIR}/${target}-bundle/AppIcon.plist" ${target} ${bundle_id}
      VERBATIM)
  endif()
endif()
