// Helps the game to fill screens that are taller than its 16:9 stage. See set_view in window.c.
// The addresses belong to version 1.1.21239.
#include "window.h"
#include "sdl_bridge.h"
#include <string.h>

#define WIDTH 1280
#define HEIGHT 720
#define MOVIE_CLIP 0x140ed3f10

void w64_add_override(uint64_t va, w64_fn fn, const char *name);
void L_00014098CBB0(CPU *c); // draws a MovieClip or a similar component

typedef enum { KEEP, ZOOM, STRETCH } Fit;

// Most scenes have spare art above and below the stage. These may end at its edges.
static Fit fit_component(uint64_t component) {
    switch (component ? rd64(component) : 0) {
    case 0x140ed6688: // Transition
    case 0x140f14c30: // BossIntroCutscene
    case 0x140ed4770: // CatAdventureCutscene
    case 0x140f15e28: // ChapterIntroCutscene
    case 0x140f15f10: // HouseBossSaveScumCutscene
        return ZOOM;
    case 0x140ed64a8: // NPCDialogController
    case 0x140f09a20: // WorldEvent
    case 0x140f03a88: // Shop
    case 0x140f05180: // PauseMenu
        return STRETCH;
    }
    return KEEP;
}

static bool is_named(uint64_t clip, const char *name) {
    uint64_t text = clip + 0xa8, length = rd64(text + 0x10);
    if (rd64(text + 0x18) > 15) text = rd64(text);
    return length == strlen(name) && !memcmp((const void *)text, name, length);
}

static Fit fit_clip(uint64_t clip) {
    uint64_t entity = rd64(clip + 0x18), components = rd64(entity + 0x28);
    uint32_t count = rd32(entity + 0x24);
    for (uint32_t i = 0; i < count; i++) {
        Fit fit = fit_component(rd64(components + 8 * i));
        if (fit) return fit;
    }
    return is_named(clip, "SaveFileSelectionScreen") ? STRETCH : KEEP;
}

typedef struct { double x, y, z, width, height; } Placement;

static bool same(Placement a, Placement b) {
    return a.x == b.x && a.y == b.y && a.width == b.width && a.height == b.height;
}

// Scales a clip about the center of the stage, unless the game itself has placed it. Interactive
// scenes have buttons near the sides, so those are zoomed less and stretched by up to 5%.
static void grow(uint64_t clip, Fit fit) {
    static const Placement normal = {.width = 1, .height = 1};
    static Placement last[] = {normal, normal, normal};
    double height = view_height, width = fit == ZOOM ? height : (1 + height) / 2;
    Placement grown = {(1 - width) * WIDTH / 2, (1 - height) * HEIGHT / 2, 0, width, height};
    uint64_t transform = rd64(clip + 0x40);
    Placement *now = (Placement *)(transform + 0x38), *next = (Placement *)(transform + 0x80);
    if (same(*next, grown) || !(same(*next, normal) || same(*next, last[fit]))) return;
    last[fit] = grown;
    grown.z = next->z;
    *now = *next = grown;
}

static void draw_clip(CPU *c) {
    uint64_t clip = c->rcx;
    if (rd64(clip) == MOVIE_CLIP) {
        Fit fit = fit_clip(clip);
        if (fit) grow(clip, fit);
    }
    L_00014098CBB0(c);
}

void L_000140829A00(CPU *c); // updates a SwfCutscene
static void update_cutscene(CPU *c) {
    uint64_t clip = rd64(c->rcx + 0x108);
    if (clip) grow(clip, ZOOM);
    L_000140829A00(c);
}

__attribute__((constructor)) static void widescreen_init(void) {
    w64_add_override(0x14098CBB0, draw_clip, "MovieClip::draw");
    w64_add_override(0x140829A00, update_cutscene, "SwfCutscene::update");
}
