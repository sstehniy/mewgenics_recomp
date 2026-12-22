include(FetchContent)

# The Darwin fork also contains pcrecomp 35548b8 with the Mewgenics patches,
# glslang 14.3.0, SPIRV-Cross, and the SDL/GL entry point tables.
FetchContent_Declare(port
  URL https://codeload.github.com/Wahadinho/Mewgenics-iOS/tar.gz/39f596ba9b33d1180b67a1a5bab6f393decbba88
  URL_HASH SHA256=aad15b4a29f443f4ce455fee6a2b861e8b20530eab847c001b9809a76b865505)
FetchContent_Declare(sdl3
  URL https://github.com/libsdl-org/SDL/releases/download/release-3.2.12/SDL3-3.2.12.tar.gz
  URL_HASH SHA256=9734f308e130c64a2b4df6bca5884c5aca577ee6c7c77ab3379474ea85e51f96)

# Match the guest's SDL dynapi table. The game draws through src/gpu.mm.
set(SDL_SHARED OFF)
set(SDL_STATIC ON)
set(SDL_TEST_LIBRARY OFF)
set(SDL_TESTS OFF)
set(SDL_EXAMPLES OFF)
set(SDL_OPENGL OFF)
set(SDL_OPENGLES OFF)
set(SDL_METAL ON)
set(SDL_VULKAN OFF)
FetchContent_MakeAvailable(port sdl3)
set(port "${port_SOURCE_DIR}")
set(third_party "${port}/third_party")
set(runtime "${port}/runtime")

set(ENABLE_OPT OFF)
set(GLSLANG_TESTS OFF)
set(ENABLE_GLSLANG_BINARIES OFF)
set(ENABLE_HLSL OFF)
set(GLSLANG_ENABLE_INSTALL OFF)
add_subdirectory("${third_party}/glslang-14.3.0" glslang EXCLUDE_FROM_ALL)
set(SPIRV_CROSS_CLI OFF)
set(SPIRV_CROSS_ENABLE_TESTS OFF)
set(SPIRV_CROSS_ENABLE_HLSL OFF)
set(SPIRV_CROSS_ENABLE_MSL ON)
set(SPIRV_CROSS_ENABLE_CPP OFF)
set(SPIRV_CROSS_ENABLE_REFLECT OFF)
set(SPIRV_CROSS_ENABLE_C_API OFF)
set(SPIRV_CROSS_ENABLE_UTIL OFF)
add_subdirectory("${third_party}/SPIRV-Cross-vulkan-sdk-1.4.304.0" spirv-cross EXCLUDE_FROM_ALL)
