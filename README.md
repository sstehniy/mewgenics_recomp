# Mewgenics for Apple Silicon

This repository prepares and tests a native ARM64 toolchain for the Windows x64 build **1.1.21239**. The current target runs a small test program and draws through ANGLE Metal. Game translation and startup are still ahead.

## Setup

Use an Apple Silicon Mac with a graphical login, Xcode or Command Line Tools, native Python 3.11+, CMake 3.24+, Ninja and Zig. Zig supplies the Windows linker for the test. On a Mac with Homebrew, install missing tools with `brew install python@3.11 cmake ninja zig`. Set `PYTHON` to select an interpreter when creating the local environment.

```sh
./setup.sh "/path/to/Mewgenics"
./verify
```

The first command verifies both files by SHA-256, links only `Mewgenics.exe` and `resources.gpak` under `game/`, downloads pinned dependencies into `build/` and runs both tests. It accepts the installation directory or its parent. Keep the original files in place. Subsequent setup runs can omit the path. Git ignores the links, environment, dependencies and generated output.

`./verify` checks the executable hash and archive size, rebuilds changed test code and runs the tests. Use `./verify --full` to recheck the full 5.1 GB archive. Set `JOBS` to change the default of six build jobs. For details see `build/configure.log`, `build/compile.log` and `build/native/Testing/Temporary/LastTest.log`.

## What the tests cover

- **Win64** builds [a freestanding x64 executable](tests/fixture.c) at the game's preferred image base. The patched recompiler translates it to C, Apple Clang produces ARM64 code, and the runtime runs two thread-local storage callbacks before the entry point. The expected return value is 42.
- **Metal** creates a hidden SDL3 window. The [graphics test](tests/preflight.c) sends desktop GLSL through the Win64 bridge and the shader translator, draws a triangle and checks the pixel color and buffer swap. It fails unless ANGLE reports a Metal renderer.

The build uses the [Darwin fork](https://github.com/Wahadinho/Mewgenics-iOS/tree/39f596ba9b33d1180b67a1a5bab6f393decbba88) of [mewgenics-android](https://github.com/platypus03-afk/mewgenics-android) for its runtime and patched [pcrecomp](https://github.com/sp00nznet/pcrecomp/tree/35548b8d0fd8aa853da67edcf7cd6134f6b9cdc7). It links SDL 3.2.12 and [Godot's macOS ARM64 ANGLE libraries](https://github.com/godotengine/godot-angle-static/releases/tag/chromium/8118). The pins are in [Dependencies.cmake](cmake/Dependencies.cmake) and [requirements.txt](tools/requirements.txt).

The only input to the translator is the test fixture. There is no game launch target yet.
