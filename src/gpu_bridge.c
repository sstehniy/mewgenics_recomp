// Connects the game's OpenGL imports and SDL's window calls to the Metal renderer.
#include "gpu.h"
#include "sdl_bridge.h"
#include <SDL3/SDL.h>
#include <unistd.h>

typedef struct {
    const char *name;
    w64_fn fn;
} gl_thunk_t;
extern const gl_thunk_t gl_thunks[]; // argument conversion for every OpenGL function
extern const unsigned gl_thunk_count;
void w64_slotstat_report(uint64_t frames);
void w64_input_tick(SDL_Window *window, uint64_t frame, double seconds);

int w64_glcheck;
void gl_check(const char *name) { (void)name; }
void *gl_host_proc(const char *name) { return gpu_proc(name); }

uint64_t w64_gl_proc(const char *name) {
    uint64_t own = w64_hostfn_named("OPENGL32.dll", name);
    if (own) return own;
    if (gpu_proc(name))
        for (unsigned i = 0; i < gl_thunk_count; i++)
            if (!strcmp(name, gl_thunks[i].name)) return w64_hostfn(gl_thunks[i].name, gl_thunks[i].fn);
    if (w64_trace >= 2) w64_log("[gpu] no entry point %s", name);
    return 0;
}
void w64_gl_on_context(void) {}
// gl_thunks.c expects this one from the runtime's OpenGL ES layer.
void es_glTexImage2D(CPU *c) {
    void (*upload)(uint32_t, int, int, int, int, int, uint32_t, uint32_t, const void *) = gpu_proc("glTexImage2D");
    upload(AU(0), AI(1), AI(2), AI(3), AI(4), AI(5), AU(6), AU(7), AP(8));
    RETV();
}

// The generated table leaves these out.
static void glGetString_(CPU *c) {
    const uint8_t *(*get)(uint32_t) = gpu_proc("glGetString");
    RET((uintptr_t)get(AU(0)));
}
static void glGetStringi_(CPU *c) {
    const uint8_t *(*get)(uint32_t, uint32_t) = gpu_proc("glGetStringi");
    RET((uintptr_t)get(AU(0), AU(1)));
}
static void glShaderSource_(CPU *c) {
    void (*set)(uint32_t, int, const void *, const void *) = gpu_proc("glShaderSource");
    set(AU(0), AI(1), AP(2), AP(3));
    RETV();
}

static void wglGetProcAddress_(CPU *c) { RET(w64_gl_proc(AS(0))); }
static void wglGetCurrentDC_(CPU *c) { RET(0x1234); }

// ---------------------------------------------------------------------------- frames

static uint64_t frames;
uint64_t w64_frame_count(void) { return frames; }

static void capture(const char *path) {
    int width, height;
    uint8_t *pixels = gpu_read_frame(&width, &height);
    FILE *file = pixels ? fopen(path, "wb") : NULL;
    if (file) {
        fprintf(file, "P6\n%d %d\n255\n", width, height);
        uint8_t *row = malloc(width * 3);
        for (int y = height - 1; y >= 0; y--) {
            for (int x = 0; x < width; x++) memcpy(row + 3 * x, pixels + 4 * ((size_t)y * width + x), 3);
            fwrite(row, 3, width, file);
        }
        free(row);
        fclose(file);
    }
    free(pixels);
}
// W64_SHOT_DIR saves a frame every W64_SHOT_EVERY seconds, and req.ppm when a file named req appears.
static void capture_requests(double seconds) {
    static double last = -1e9;
    const char *directory = getenv("W64_SHOT_DIR"), *every = getenv("W64_SHOT_EVERY");
    if (!directory) return;
    char path[1024], request[1024];
    if (seconds - last >= (every ? atof(every) : 5)) {
        snprintf(path, sizeof path, "%s/f%06llu_%05.1fs.ppm", directory, (unsigned long long)frames, seconds);
        capture(path);
        last = seconds;
    }
    snprintf(request, sizeof request, "%s/req", directory);
    if (access(request, F_OK)) return;
    snprintf(path, sizeof path, "%s/req.ppm", directory);
    capture(path);
    unlink(request);
}

static void SDL_GL_SwapWindow_(CPU *c) {
    static uint64_t start, report, last;
    uint64_t now = SDL_GetTicksNS();
    if (!start) start = report = now;
    frames++;
    capture_requests((now - start) / 1e9);
    if (now - report >= 5000000000ull) {
        w64_log("[fps] %.1f (frame %llu)", (frames - last) * 1e9 / (now - report), (unsigned long long)frames);
        w64_slotstat_report(frames - last);
        report = now;
        last = frames;
    }
    w64_input_tick(AP(0), frames, (now - start) / 1e9);
    gpu_present();
    RET(1);
}

// ---------------------------------------------------------------------------- the "OpenGL context"

static int attributes[64], interval = 1;
static SDL_Window *current;
static char context; // only its address matters

static void SDL_GL_SetAttribute_(CPU *c) {
    if (AU(0) < SDL_arraysize(attributes)) attributes[AU(0)] = AI(1);
    RET(1);
}
static void SDL_GL_GetAttribute_(CPU *c) {
    bool known = AU(0) < SDL_arraysize(attributes);
    if (A(1)) wr32(A(1), known ? attributes[AU(0)] : 0);
    RET(known);
}
static void SDL_GL_CreateContext_(CPU *c) {
    current = AP(0);
    RET(gpu_attach(current) ? (uintptr_t)&context : 0);
}
static void SDL_GL_MakeCurrent_(CPU *c) {
    current = A(1) ? AP(0) : NULL;
    RET(current ? gpu_attach(current) : true);
}
static void SDL_GL_DestroyContext_(CPU *c) {
    current = NULL;
    RET(gpu_attach(NULL));
}
static void SDL_GL_SetSwapInterval_(CPU *c) {
    interval = AI(0);
    gpu_set_vsync(interval != 0);
    RET(1);
}
static void SDL_GL_GetSwapInterval_(CPU *c) {
    if (A(0)) wr32(A(0), interval);
    RET(1);
}
static void SDL_GL_GetCurrentContext_(CPU *c) { RET(current ? (uintptr_t)&context : 0); }
static void SDL_GL_GetCurrentWindow_(CPU *c) { RET((uintptr_t)current); }
static void SDL_GL_GetProcAddress_(CPU *c) { RET(w64_gl_proc(AS(0))); }
static void return_true(CPU *c) { RET(1); }
static void return_false(CPU *c) { RET(0); }

static const w64_export_t exports[] = {
    {"OPENGL32.dll", "wglGetProcAddress", wglGetProcAddress_},
    {"OPENGL32.dll", "wglGetCurrentDC", wglGetCurrentDC_},
    {"OPENGL32.dll", "glGetString", glGetString_},
    {"OPENGL32.dll", "glGetStringi", glGetStringi_},
    {"OPENGL32.dll", "glShaderSource", glShaderSource_},
    {"w64sdl.dll", "SDL_GL_SwapWindow", SDL_GL_SwapWindow_},
    {"w64sdl.dll", "SDL_GL_SetAttribute", SDL_GL_SetAttribute_},
    {"w64sdl.dll", "SDL_GL_GetAttribute", SDL_GL_GetAttribute_},
    {"w64sdl.dll", "SDL_GL_CreateContext", SDL_GL_CreateContext_},
    {"w64sdl.dll", "SDL_GL_MakeCurrent", SDL_GL_MakeCurrent_},
    {"w64sdl.dll", "SDL_GL_DestroyContext", SDL_GL_DestroyContext_},
    {"w64sdl.dll", "SDL_GL_SetSwapInterval", SDL_GL_SetSwapInterval_},
    {"w64sdl.dll", "SDL_GL_GetSwapInterval", SDL_GL_GetSwapInterval_},
    {"w64sdl.dll", "SDL_GL_GetCurrentContext", SDL_GL_GetCurrentContext_},
    {"w64sdl.dll", "SDL_GL_GetCurrentWindow", SDL_GL_GetCurrentWindow_},
    {"w64sdl.dll", "SDL_GL_GetProcAddress", SDL_GL_GetProcAddress_},
    {"w64sdl.dll", "SDL_GL_LoadLibrary", return_true},
    {"w64sdl.dll", "SDL_GL_UnloadLibrary", return_true},
    {"w64sdl.dll", "SDL_GL_ResetAttributes", return_true},
    {"w64sdl.dll", "SDL_GL_ExtensionSupported", return_false},
    {0},
};

// The first match wins, so this file must be linked before sdl_bridge.c.
__attribute__((constructor)) static void gpu_bridge_init(void) {
    static w64_export_t gl[256];
    unsigned count = 0;
    for (unsigned i = 0; i < gl_thunk_count && count < SDL_arraysize(gl) - 1; i++)
        if (gpu_proc(gl_thunks[i].name))
            gl[count++] = (w64_export_t){"OPENGL32.dll", gl_thunks[i].name, gl_thunks[i].fn};
    w64_register(exports);
    w64_register(gl);
}
