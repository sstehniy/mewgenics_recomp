# Mewgenics for Apple Silicon

This repository recompiles the Windows x64 build **1.1.21239** into a native ARM64 macOS program with its own Metal renderer. It boots, starts and loads games, and plays through the first adventure: whole battles, a boss, level-ups, events and the return to the house. Later areas, controllers and long sessions are untested.

## Setup

Use an Apple Silicon Mac with a graphical login, Xcode or Command Line Tools, native Python 3.11+, CMake 3.24+, Ninja and Zig. Zig supplies the Windows linker for the test. On a Mac with Homebrew, install missing tools with `brew install python@3.11 cmake ninja zig`. Set `PYTHON` to select an interpreter when creating the local environment.

```sh
./setup.sh "/path/to/Mewgenics"
./verify
```

The first command verifies both files by SHA-256, links only `Mewgenics.exe` and `resources.gpak` under `game/`, downloads pinned dependencies into `build/` and runs the tests. It accepts the installation directory or its parent. Keep the original files in place. Subsequent setup runs can omit the path. Git ignores the links, environment, dependencies and generated output.

`./verify` checks the executable hash and archive size, rebuilds changed test code and runs the tests. Use `./verify --full` to recheck the full 5.1 GB archive. Set `JOBS` to change the default of six build jobs. For details see `build/configure.log`, `build/compile.log` and `build/native/Testing/Temporary/LastTest.log`.

## Build and run

```sh
./translate.sh
./compile.sh
open build/native/Mewgenics.app
```

`./translate.sh` converts `Mewgenics.exe` to C in `build/game/gen`. Expect 56,259 functions, zero lift errors and 1,940 untranslated sites. Most of those sites are AVX code, which the runtime's CPUID hides from the game, or data decoded as instructions. The runtime logs a `[todo]` line for any site it reaches. Set `W64_TODO_FATAL=1` to stop there instead.

`./compile.sh` compiles the result and links it with the [macOS host](src/main.c) as `build/native/Mewgenics.app`. Both scripts leave unchanged files alone, so repeat runs only rebuild what changed. Logs are in `build/game/`.

`./install.sh` puts the app in `/Applications` with its own copy of the game files, so it no longer needs this repository. On the same APFS disk the copy takes no extra space. Run it again after each build.

`./package.sh` makes `build/Mewgenics.dmg` with the same app inside. The image contains the game files, so don't share it. The app is not notarized: on another Mac, allow it once under System Settings > Privacy & Security.

A fresh build reads the game files from `game/`. Saves and settings go to `~/Library/Application Support/Mewgenics Recomp`. Run `build/native/Mewgenics.app/Contents/MacOS/Mewgenics` with `--game DIR` or `--user DIR` to change either.

Runtime changes for macOS live in `patches/` and are applied to copies of the pinned sources:

- **`sdl_bridge.c`** converts the pointer from points to pixels, which the game expects on Retina displays.

## Display and Game Mode

[window.c](src/window.c) handles the game's window. The game has no resolution setting: full screen uses the display's current resolution and follows it when it changes. It fills 16:9 and 16:10 screens and adds black bars on other shapes. [widescreen.c](src/widescreen.c) enlarges the scenes whose art ends at 16:9, such as cutscenes and transitions. Its Fullscreen setting uses macOS's own full screen, which Game Mode requires.

macOS turns Game Mode on by itself when the app is in front in full screen. Check it with `xcrun gamepolicyctl game-mode status`. If the policy is disabled, `xcrun gamepolicyctl game-mode set auto` restores the default.

## Graphics

The game's own code still makes OpenGL calls. [gpu_bridge.c](src/gpu_bridge.c) receives them, [gpu.mm](src/gpu.mm) carries them out directly in Metal, and [gpu_shader.cpp](src/gpu_shader.cpp) translates the game's GLSL to Metal's shading language when the game loads each shader. macOS OpenGL and ANGLE are not involved.

The renderer covers the functions this game can call, not OpenGL in general. It logs a `[gpu] PROBLEM` line the first time the game asks for something it does not support.

`tools/run_test.sh NAME SECONDS [VAR=value ...]` launches the game with separate test saves and writes a log and frame captures to `build/run/`. Useful variables are `W64_INPUT` (scripted input), `W64_TRACE=1` and `MTL_DEBUG_LAYER=1` (Apple's Metal checks). Add `W64_TOUCH=1` for scripted clicks, because the game otherwise reads the real pointer.

## What the tests cover

- **Win64** builds [a freestanding x64 executable](tests/fixture.c) at the game's preferred image base. The patched recompiler translates it to C, Apple Clang produces ARM64 code, and the runtime runs two thread-local storage callbacks before the entry point. The expected return value is 42.
- **Metal** creates a hidden SDL3 window. The [graphics test](tests/preflight.c) draws through the Win64 bridge and checks the pixels for orientation, textures, multisampling, stencil, buffer updates and partial clears.
- **Shaders** copies the game's shaders out of the archive, builds each one in both of the game's modes and draws with it. It skips `cursor_latched.shader`, which needs OpenGL 4.3 and which the game replaces with `cursor_basic.shader`.

The build uses the [Darwin fork](https://github.com/Wahadinho/Mewgenics-iOS/tree/39f596ba9b33d1180b67a1a5bab6f393decbba88) of [mewgenics-android](https://github.com/platypus03-afk/mewgenics-android) for its runtime and patched [pcrecomp](https://github.com/sp00nznet/pcrecomp/tree/35548b8d0fd8aa853da67edcf7cd6134f6b9cdc7). It links SDL 3.2.12, glslang and SPIRV-Cross. The pins are in [Dependencies.cmake](cmake/Dependencies.cmake) and [requirements.txt](tools/requirements.txt).
