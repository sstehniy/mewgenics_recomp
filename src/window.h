// The game's window. The game counts in pixels, as programs do on Windows, and macOS in points.
#pragma once
#include <SDL3/SDL.h>

float window_scale(void); // pixels per point
void window_event(SDL_Event *event); // converts an event from points to pixels
extern double view_height; // relative to the 16:9 stage, 1 or more
