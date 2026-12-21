#include "sdl_bridge.h"
#include <SDL3/SDL.h>
#include <SDL3/SDL_opengles2.h>

#ifndef __arm64__
#error "Preflight requires a native ARM64 host"
#endif

// The iOS host supplies these hooks for its watchdog and application lifecycle.
void mew_set_thread_op(const char *op) { (void)op; }
void mew_boot_log(const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    vfprintf(stderr, fmt, args);
    va_end(args);
    fputc('\n', stderr);
}
void w64_shutdown(int code) {
    fprintf(stderr, "Unexpected guest shutdown (%d)\n", code);
    exit(1);
}

// Use the runtime's Win64 entry points so the test covers shader stage tracking,
// desktop GLSL translation and the GLES dispatch table together.
static GLuint compile_stage(GLenum stage, const char *source) {
    uint64_t create = w64_gl_proc("glCreateShader");
    uint64_t upload = w64_gl_proc("glShaderSource");
    uint64_t compile = w64_gl_proc("glCompileShader");
    if (!create || !upload || !compile) {
        fputs("Missing shader entry point\n", stderr);
        return 0;
    }
    CPU *cpu = w64_cpu();
    uint64_t shader = w64_call(cpu, create, 1, (uint64_t)stage);
    if (!shader) return 0;
    w64_call(cpu, upload, 4, shader, (uint64_t)1, (uintptr_t)&source, (uint64_t)0);
    w64_call(cpu, compile, 1, shader);
    GLint ok;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[2048];
        glGetShaderInfoLog(shader, sizeof log, NULL, log);
        fprintf(stderr, "Shader compilation failed: %s\n", log);
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}

static bool draw(void) {
    const char *renderer = (const char *)glGetString(GL_RENDERER);
    if (!renderer || !strstr(renderer, "ANGLE") || !strstr(renderer, "Metal")) {
        fprintf(stderr, "Expected ANGLE Metal, received %s\n", renderer ? renderer : "(null)");
        return false;
    }
    uint64_t draw_arrays = w64_gl_proc("glDrawArrays");
    if (!SDL_GL_GetProcAddress("glDrawArrays") || !draw_arrays) {
        fputs("Missing OpenGL draw entry point\n", stderr);
        return false;
    }
    GLuint vs = compile_stage(GL_VERTEX_SHADER,
        "#version 150\n"
        "void main() { vec2 v = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);"
        " gl_Position = vec4(v * 2.0 - 1.0, 0.0, 1.0); }");
    GLuint fs = compile_stage(GL_FRAGMENT_SHADER,
        "#version 150\n"
        "out vec4 color; void main() { color = vec4(0.25, 0.5, 0.75, 1.0); }");
    if (!vs || !fs) return false;
    GLuint program = glCreateProgram();
    glAttachShader(program, vs);
    glAttachShader(program, fs);
    glDeleteShader(vs);
    glDeleteShader(fs);
    glLinkProgram(program);
    GLint linked;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log[2048];
        glGetProgramInfoLog(program, sizeof log, NULL, log);
        fprintf(stderr, "Shader link failed: %s\n", log);
        return false;
    }
    glUseProgram(program);
    glViewport(0, 0, 32, 32);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    w64_call(w64_cpu(), draw_arrays, 3, (uint64_t)GL_TRIANGLES, (uint64_t)0, (uint64_t)3);
    GLubyte pixel[4] = {0};
    glReadPixels(16, 16, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    glDeleteProgram(program);
    GLenum error = glGetError();
    printf("%s, RGBA %d %d %d %d, GL error %#x\n", renderer,
           pixel[0], pixel[1], pixel[2], pixel[3], error);
    return error == GL_NO_ERROR && abs(pixel[0] - 64) <= 1 &&
           abs(pixel[1] - 128) <= 1 && abs(pixel[2] - 191) <= 1 && pixel[3] == 255;
}

static int metal_test(void) {
    w64_gles = 1;
    SDL_SetHint(SDL_HINT_OPENGL_ES_DRIVER, "1");
    if (!SDL_Init(SDL_INIT_VIDEO) ||
        !SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_ES) ||
        !SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 3) ||
        !SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 0) ||
        !SDL_GL_SetAttribute(SDL_GL_STENCIL_SIZE, 8)) {
        fprintf(stderr, "SDL setup failed: %s\n", SDL_GetError());
        return 1;
    }
    SDL_Window *window = SDL_CreateWindow("Metal preflight", 64, 64, SDL_WINDOW_OPENGL | SDL_WINDOW_HIDDEN);
    SDL_GLContext context = window ? SDL_GL_CreateContext(window) : NULL;
    if (!context) {
        fprintf(stderr, "SDL context failed: %s\n", SDL_GetError());
        return 1;
    }
    w64_gl_on_context();
    bool ok = draw();
    if (ok && !SDL_GL_SwapWindow(window)) {
        fprintf(stderr, "Swap failed: %s\n", SDL_GetError());
        ok = false;
    }
    SDL_GL_DestroyContext(context);
    SDL_DestroyWindow(window);
    SDL_Quit();
    w64_thread_detach();
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--metal")) return metal_test();
    if (argc == 3 && !strcmp(argv[1], "--fixture")) {
        if (w64_load(argv[2])) return 1;
        int result = w64_run_entry();
        printf("Win64 to ARM64 fixture returned %d (expected 42)\n", result);
        return result == 42 ? 0 : 1;
    }
    return 2;
}
