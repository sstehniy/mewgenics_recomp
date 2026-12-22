// Metal renderer behind the game's graphics calls.
#pragma once
#include <SDL3/SDL.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif

// The window needs SDL_WINDOW_METAL. Pass NULL to detach.
bool gpu_attach(SDL_Window *window);
void gpu_present(void);
void gpu_set_vsync(bool on);
// The function behind an OpenGL name, or NULL if the game never calls it.
void *gpu_proc(const char *name);
// The finished frame as tightly packed RGBA rows, bottom row first. Free it with free().
uint8_t *gpu_read_frame(int *width, int *height);
// Number of distinct requests that the renderer could not handle. Each is logged once.
int gpu_problem_count(void);

#ifdef __cplusplus
}
#endif
