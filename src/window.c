#include "window.h"
#include "sdl_bridge.h"
#include <string.h>

static SDL_Window *window;
static int width, height; // the size to use after full screen, in points

float window_scale(void) {
    float scale = window ? SDL_GetWindowPixelDensity(window) : 0;
    return scale > 0 ? scale : 1;
}

double view_height = 1;

// The game adds black bars around its 1280x720 stage. It can also show more of its scenes instead,
// and they are drawn for that up to about 16:10.
static void set_view(uint64_t app, int w, int h) {
    double height = h * 16.0 / (w * 9.0);
    bool fill = height > 1 && height < 1.15;
    view_height = fill ? height : 1;
    wr8(app + 0xd9f, !fill); // whether to add bars
}

// The game reads resize events only in windowed mode. Otherwise it would keep drawing at the old
// size after the display changes. These addresses belong to version 1.1.21239.
static void set_game_size(int w, int h) {
    uint64_t app = rd64(0x1413c4a30);
    if (!app || w <= 0 || h <= 0) return;
    wr32(app + 0xde0, w);
    wr32(app + 0xde4, h);
    set_view(app, w, h);
}

void window_event(SDL_Event *e) {
    float s = window_scale();
    switch (e->type) {
    case SDL_EVENT_MOUSE_MOTION:
        e->motion.x *= s;
        e->motion.y *= s;
        e->motion.xrel *= s;
        e->motion.yrel *= s;
        break;
    case SDL_EVENT_MOUSE_BUTTON_DOWN:
    case SDL_EVENT_MOUSE_BUTTON_UP:
        e->button.x *= s;
        e->button.y *= s;
        break;
    case SDL_EVENT_MOUSE_WHEEL:
        e->wheel.mouse_x *= s;
        e->wheel.mouse_y *= s;
        break;
    case SDL_EVENT_WINDOW_RESIZED:
        SDL_GetWindowSizeInPixels(window, &e->window.data1, &e->window.data2);
        // fall through
    case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
        set_game_size(e->window.data1, e->window.data2);
        break;
    }
}

static bool center(void) {
    int middle = SDL_WINDOWPOS_CENTERED_DISPLAY(SDL_GetDisplayForWindow(window));
    return SDL_SetWindowPosition(window, middle, middle);
}
static bool is_fullscreen(void) { return SDL_GetWindowFlags(window) & SDL_WINDOW_FULLSCREEN; }

// Game Mode needs macOS's own full screen, so that also stands in for the game's borderless window.
static void set_fullscreen(bool on) {
    if (is_fullscreen() == on) return;
    SDL_SetWindowFullscreen(window, on);
    SDL_SyncWindow(window); // the game reads the new size right away
    if (on || width <= 0) return;
    SDL_SetWindowSize(window, width, height);
    center();
    SDL_SyncWindow(window);
}

static void to_points(int *w, int *h, float scale) {
    // This is the game's default. On a Retina display it would be tiny in pixels.
    if (*w == 1280 && *h == 720) return;
    *w = SDL_lroundf(*w / scale);
    *h = SDL_lroundf(*h / scale);
}

static void SDL_CreateWindow_(CPU *c) {
    int w = AI(1), h = AI(2);
    SDL_WindowFlags flags = (SDL_WindowFlags)A(3);
    const SDL_DisplayMode *mode = SDL_GetDesktopDisplayMode(SDL_GetPrimaryDisplay());
    to_points(&w, &h, mode ? mode->pixel_density : 1);
    if (flags & SDL_WINDOW_BORDERLESS) {
        flags = (flags & ~SDL_WINDOW_BORDERLESS) | SDL_WINDOW_FULLSCREEN;
        w = 1280, h = 720; // for leaving full screen with the green button
    }
    if (flags & SDL_WINDOW_OPENGL) flags = (flags & ~SDL_WINDOW_OPENGL) | SDL_WINDOW_METAL; // drawn by gpu.mm
    window = SDL_CreateWindow(AS(0), w, h, flags | SDL_WINDOW_RESIZABLE);
    if (window) SDL_SyncWindow(window);
    w64_log("[window] create %dx%d flags %#llx: %s", w, h, (unsigned long long)flags, window ? "ok" : SDL_GetError());
    RET((uintptr_t)window);
}
static void SDL_DestroyWindow_(CPU *c) {
    if (AP(0) == (void *)window) window = NULL;
    SDL_DestroyWindow(AP(0));
    RETV();
}

// The game switches modes with a series of calls. The last one, for the border, decides.
static void SDL_SetWindowFullscreen_(CPU *c) {
    if ((uint8_t)A(1)) set_fullscreen(true);
    RET(1);
}
static void SDL_SetWindowBordered_(CPU *c) {
    set_fullscreen(!(uint8_t)A(1));
    RET(1);
}
static void SDL_SetWindowResizable_(CPU *c) { RET(1); }
static void SDL_SetWindowSize_(CPU *c) {
    width = AI(1);
    height = AI(2);
    to_points(&width, &height, window_scale());
    RET(is_fullscreen() || SDL_SetWindowSize(window, width, height));
}
static void SDL_SetWindowPosition_(CPU *c) { RET(is_fullscreen() || center()); } // it only ever centers

static void SDL_GetWindowSizeInPixels_(CPU *c) {
    int w = 0, h = 0;
    bool ok = SDL_GetWindowSizeInPixels(AP(0), &w, &h);
    if (A(1)) wr32(A(1), w);
    if (A(2)) wr32(A(2), h);
    RET(ok);
}
static void SDL_GetWindowPosition_(CPU *c) {
    int x = 0, y = 0;
    bool ok = SDL_GetWindowPosition(AP(0), &x, &y);
    if (A(1)) wr32(A(1), SDL_lroundf(x * window_scale()));
    if (A(2)) wr32(A(2), SDL_lroundf(y * window_scale()));
    RET(ok);
}

static void SDL_GetGlobalMouseState_(CPU *c) {
    float *x = AP(0), *y = AP(1), px, py;
    SDL_MouseButtonFlags buttons = SDL_GetGlobalMouseState(&px, &py);
    if (x) *x = px * window_scale();
    if (y) *y = py * window_scale();
    RET(buttons);
}
static void SDL_WarpMouseInWindow_(CPU *c) {
    float x, y;
    memcpy(&x, &c->xmm[1], 4);
    memcpy(&y, &c->xmm[2], 4);
    SDL_WarpMouseInWindow(AP(0), x / window_scale(), y / window_scale());
    RETV();
}

// The game takes its update rate from the display, so it always sees 60 Hz.
static const SDL_DisplayMode *guest_mode(const SDL_DisplayMode *mode) {
    static SDL_DisplayMode m;
    if (!mode) return NULL;
    m = *mode;
    m.w = SDL_lroundf(m.w * m.pixel_density);
    m.h = SDL_lroundf(m.h * m.pixel_density);
    m.pixel_density = 1;
    m.refresh_rate = 60;
    m.refresh_rate_numerator = 60;
    m.refresh_rate_denominator = 1;
    return &m;
}
static void SDL_GetCurrentDisplayMode_(CPU *c) { RET((uintptr_t)guest_mode(SDL_GetCurrentDisplayMode((SDL_DisplayID)A(0)))); }
static void SDL_GetDesktopDisplayMode_(CPU *c) { RET((uintptr_t)guest_mode(SDL_GetDesktopDisplayMode((SDL_DisplayID)A(0)))); }

#define F(name) {"w64sdl.dll", #name, name##_}
static const w64_export_t exports[] = {
    F(SDL_CreateWindow), F(SDL_DestroyWindow), F(SDL_SetWindowFullscreen), F(SDL_SetWindowBordered),
    F(SDL_SetWindowResizable), F(SDL_SetWindowSize), F(SDL_SetWindowPosition), F(SDL_GetWindowSizeInPixels),
    F(SDL_GetWindowPosition), F(SDL_GetGlobalMouseState), F(SDL_WarpMouseInWindow),
    F(SDL_GetCurrentDisplayMode), F(SDL_GetDesktopDisplayMode), {0},
};
#undef F

// The first match wins, so this file must be linked before sdl_bridge.c.
__attribute__((constructor)) static void window_init(void) { w64_register(exports); }
