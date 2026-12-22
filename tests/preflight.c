#include "gpu.h"
#include "sdl_bridge.h"
#include <SDL3/SDL.h>
#define GL_GLEXT_PROTOTYPES
#include <SDL3/SDL_opengl.h>
#include <dirent.h>

#ifndef __arm64__
#error "Preflight requires a native ARM64 host"
#endif

// The iOS host supplies these hooks for its watchdog and application lifecycle.
void mew_set_thread_op(const char *op) { (void)op; }
void mew_boot_log(const char *format, ...) { (void)format; }
void w64_shutdown(int code) {
    fprintf(stderr, "Unexpected guest shutdown (%d)\n", code);
    exit(1);
}

// Calls go through the Win64 bridge, as the game's do.
static uint64_t call(const char *name, int count, const uint64_t *arguments) {
    uint64_t function = w64_gl_proc(name);
    if (!function) {
        fprintf(stderr, "Missing %s\n", name);
        exit(1);
    }
    return w64_callv(w64_cpu(), function, count, arguments, 0);
}
#define ARGUMENTS(...) (const uint64_t[]){__VA_ARGS__}
#define GL(name, ...) call("gl" #name, sizeof ARGUMENTS(__VA_ARGS__) / 8, ARGUMENTS(__VA_ARGS__))
#define PTR(p) (uint64_t)(uintptr_t)(p)

static GLuint build(const char *name, const char *vertex, const char *fragment) {
    const char *sources[] = {vertex, fragment};
    GLuint program = GL(CreateProgram, 0), stages[2];
    for (int i = 0; i < 2; i++) {
        stages[i] = GL(CreateShader, i ? GL_FRAGMENT_SHADER : GL_VERTEX_SHADER);
        GL(ShaderSource, stages[i], 1, PTR(&sources[i]), 0);
        GL(CompileShader, stages[i]);
        GL(AttachShader, program, stages[i]);
    }
    GL(LinkProgram, program);
    GLint linked = 0;
    GL(GetProgramiv, program, GL_LINK_STATUS, PTR(&linked));
    if (!linked) fprintf(stderr, "%s did not link\n", name);
    for (int i = 0; i < 2; i++) GL(DeleteShader, stages[i]);
    return linked ? program : 0;
}

static bool expect(const char *what, const uint8_t *frame, int width, int x, int y, int r, int g, int b) {
    const uint8_t *p = frame + 4 * (y * width + x);
    if (abs(p[0] - r) <= 1 && abs(p[1] - g) <= 1 && abs(p[2] - b) <= 1) return true;
    fprintf(stderr, "%s: expected %d %d %d, received %d %d %d\n", what, r, g, b, p[0], p[1], p[2]);
    return false;
}

static bool draw(void) {
    GLuint program = build("test shader",
        "#version 150\n"
        "in vec2 position; out vec2 at;\n"
        "void main() { at = position * 0.5 + 0.5; gl_Position = vec4(position, 0.0, 1.0); }",
        "#version 150\n"
        "uniform sampler2D image; uniform vec4 tint[2]; in vec2 at; out vec4 color;\n"
        "void main() { color = texture(image, at) * tint[1]; }");
    if (!program) return false;
    // A 1x2 texture: the bottom row is red, the top row is white.
    static const uint8_t texels[] = {255, 0, 0, 255, 255, 255, 255, 255};
    static const float quad[] = {-1, -1, 1, -1, -1, 1, 1, 1};
    static const uint32_t indices[] = {7, 7, 0, 1, 2, 2, 1, 3};
    static const float tint[] = {0, 0, 0, 0, 0.25f, 0.5f, 0.75f, 1};
    GLuint texture, array, buffers[2], renderbuffers[2], framebuffer;
    GL(GenTextures, 1, PTR(&texture));
    GL(BindTexture, GL_TEXTURE_2D, texture);
    GL(TexParameteri, GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    GL(TexParameteri, GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    GL(TexImage2D, GL_TEXTURE_2D, 0, GL_RGBA, 1, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, PTR(texels));
    GL(GenVertexArrays, 1, PTR(&array));
    GL(BindVertexArray, array);
    GL(GenBuffers, 2, PTR(buffers));
    GL(BindBuffer, GL_ARRAY_BUFFER, buffers[0]);
    GL(BufferData, GL_ARRAY_BUFFER, sizeof quad, PTR(quad), GL_STATIC_DRAW);
    GL(BindBuffer, GL_ELEMENT_ARRAY_BUFFER, buffers[1]);
    GL(BufferData, GL_ELEMENT_ARRAY_BUFFER, sizeof indices, PTR(indices), GL_STATIC_DRAW);
    GL(EnableVertexAttribArray, 0);
    GL(VertexAttribPointer, 0, 2, GL_FLOAT, 0, 0, 0);

    // Draw to a multisampled target with a stencil, then resolve it into the window.
    GL(GenFramebuffers, 1, PTR(&framebuffer));
    GL(BindFramebuffer, GL_FRAMEBUFFER, framebuffer);
    GL(GenRenderbuffers, 2, PTR(renderbuffers));
    for (int i = 0; i < 2; i++) {
        GL(BindRenderbuffer, GL_RENDERBUFFER, renderbuffers[i]);
        GL(RenderbufferStorageMultisample, GL_RENDERBUFFER, 4, i ? GL_DEPTH24_STENCIL8 : GL_RGBA8, 64, 64);
        GL(FramebufferRenderbuffer, GL_FRAMEBUFFER, i ? GL_DEPTH_STENCIL_ATTACHMENT : GL_COLOR_ATTACHMENT0,
           GL_RENDERBUFFER, renderbuffers[i]);
    }
    GL(Viewport, 0, 0, 64, 64);
    GL(Clear, GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
    GL(UseProgram, program);
    GL(Uniform4fv, GL(GetUniformLocation, program, PTR("tint")), 2, PTR(tint));
    // Mark the left half in the stencil, then draw only there.
    GL(Enable, GL_STENCIL_TEST);
    GL(Enable, GL_SCISSOR_TEST);
    GL(Scissor, 0, 0, 32, 64);
    GL(StencilFunc, GL_ALWAYS, 1, 255);
    GL(StencilOp, GL_KEEP, GL_KEEP, GL_REPLACE);
    GL(ColorMask, 0, 0, 0, 0);
    GL(DrawElementsBaseVertex, GL_TRIANGLES, 6, GL_UNSIGNED_INT, 8, 0);
    GL(ColorMask, 1, 1, 1, 1);
    GL(Disable, GL_SCISSOR_TEST);
    GL(StencilFunc, GL_EQUAL, 1, 255);
    GL(DrawElementsBaseVertex, GL_TRIANGLES, 6, GL_UNSIGNED_INT, 8, 0);
    // Changing a buffer must not affect the draws already recorded.
    static const float nowhere[8];
    GL(BufferSubData, GL_ARRAY_BUFFER, 0, sizeof nowhere, PTR(nowhere));
    GL(BindFramebuffer, GL_DRAW_FRAMEBUFFER, 0);
    GL(BlitFramebuffer, 0, 0, 64, 64, 0, 0, 64, 64, GL_COLOR_BUFFER_BIT, GL_NEAREST);
    GL(BindFramebuffer, GL_FRAMEBUFFER, 0);
    // A scissored clear takes a different path from a full one.
    GL(Enable, GL_SCISSOR_TEST);
    GL(Scissor, 48, 48, 16, 16);
    float zero = 0, one = 1;
    uint32_t z, o;
    memcpy(&z, &zero, 4);
    memcpy(&o, &one, 4);
    CPU *cpu = w64_cpu();
    const float green[] = {0, 1, 0, 1};
    for (int i = 0; i < 4; i++) cpu->xmm[i].f32[0] = green[i];
    GL(ClearColor, z, o, z, o);
    GL(Clear, GL_COLOR_BUFFER_BIT);
    GL(Disable, GL_SCISSOR_TEST);

    int width, height;
    uint8_t *frame = gpu_read_frame(&width, &height);
    bool ok = frame && width >= 64 && height >= 64
        && expect("bottom left", frame, width, 16, 8, 64, 0, 0)
        && expect("top left", frame, width, 16, 56, 64, 128, 191)
        && expect("outside the stencil", frame, width, 40, 8, 0, 0, 0)
        && expect("scissored clear", frame, width, 56, 56, 0, 255, 0);
    free(frame);
    gpu_present();
    return ok;
}

// ---------------------------------------------------------------------------- the game's shaders

// Expands includes and settings the way the game does.
static void expand(const char *directory, const char *name, bool vertex, bool attributes, char *out, size_t size) {
    char path[1024], line[4096];
    snprintf(path, sizeof path, "%s/%s", directory, name);
    FILE *file = fopen(path, "r");
    if (!file) return;
    while (fgets(line, sizeof line, file)) {
        char include[256];
        if (sscanf(line, "#include \"%255[^\"]\"", include) == 1) {
            expand(directory, include, vertex, attributes, out, size);
            strlcat(out, "\n", size);
            continue;
        }
        const char *const names[] = {"COMPILING_VERTEX_PROGRAM", "COMPILING_FRAGMENT_PROGRAM", "MATRICES_AS_ATTRIBS"};
        const bool values[] = {vertex, !vertex, attributes};
        for (int i = 0; i < 3; i++) {
            char *at = strstr(line, names[i]);
            if (!at) continue;
            *at = values[i] ? '1' : '0';
            memset(at + 1, ' ', strlen(names[i]) - 1);
        }
        char *entry = strstr(line, vertex ? "void vert(" : "void frag(");
        if (entry) memcpy(entry + 5, "main", 4);
        strlcat(out, line, size);
    }
    fclose(file);
}
static bool shaders(const char *directory) {
    DIR *files = opendir(directory);
    if (!files) {
        fprintf(stderr, "Can't open %s\n", directory);
        return false;
    }
    enum { SIZE = 1 << 17 };
    char *source[2] = {malloc(SIZE), malloc(SIZE)};
    int built = 0, failed = 0;
    GLuint array;
    GL(GenVertexArrays, 1, PTR(&array));
    GL(BindVertexArray, array);
    GL(Viewport, 0, 0, 16, 16);
    for (struct dirent *entry; (entry = readdir(files));) {
        const char *name = entry->d_name, *end = strrchr(name, '.');
        if (!end || strcmp(end, ".shader") || !strcmp(name, "std_in.shader") || !strcmp(name, "swf_lib.shader")) continue;
        // Needs OpenGL 4.3, which the renderer does not report. The game uses cursor_basic instead.
        if (!strcmp(name, "cursor_latched.shader")) continue;
        for (int attributes = 0; attributes < 2; attributes++) {
            for (int i = 0; i < 2; i++) {
                *source[i] = 0;
                expand(directory, name, i == 0, attributes, source[i], SIZE);
            }
            int before = gpu_problem_count();
            GLuint program = build(name, source[0], source[1]);
            // Drawing creates the pipeline, which checks that the stages match.
            GL(UseProgram, program);
            if (program) GL(DrawArrays, GL_TRIANGLES, 0, 3);
            if (!program || gpu_problem_count() != before) {
                fprintf(stderr, "FAILED: %s (matrices as attributes: %d)\n", name, attributes);
                failed++;
            } else built++;
        }
    }
    closedir(files);
    gpu_present();
    printf("%d shader programs built, %d failed\n", built, failed);
    return built && !failed;
}

static int metal_test(const char *directory) {
    SDL_Window *window = SDL_Init(SDL_INIT_VIDEO)
        ? SDL_CreateWindow("Metal preflight", 64, 64, SDL_WINDOW_METAL | SDL_WINDOW_HIDDEN) : NULL;
    if (!window || !gpu_attach(window)) {
        fprintf(stderr, "Metal setup failed: %s\n", SDL_GetError());
        return 1;
    }
    bool ok = (directory ? shaders(directory) : draw()) && !gpu_problem_count();
    gpu_attach(NULL);
    SDL_DestroyWindow(window);
    SDL_Quit();
    w64_thread_detach();
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--metal")) return metal_test(NULL);
    if (argc == 3 && !strcmp(argv[1], "--shaders")) return metal_test(argv[2]);
    if (argc == 3 && !strcmp(argv[1], "--fixture")) {
        if (w64_load(argv[2])) return 1;
        int result = w64_run_entry();
        printf("Win64 to ARM64 fixture returned %d (expected 42)\n", result);
        return result == 42 ? 0 : 1;
    }
    return 2;
}
