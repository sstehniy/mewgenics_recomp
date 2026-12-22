// Translates a pair of the game's GLSL shaders to Metal shading language.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

enum { GPU_VERTEX, GPU_FRAGMENT, GPU_STAGES };
// Metal refuses a shader that writes depth when the target has none, so those come in two versions.
enum { GPU_FRAGMENT_NO_DEPTH = GPU_STAGES, GPU_FUNCTIONS };
enum { GPU_MAX_ATTRIBUTES = 16, GPU_MAX_UNIFORMS = 64, GPU_UNIFORM_BUFFER = 0, GPU_ATTRIBUTE_BUFFER = 1 };

typedef struct {
    char name[64];
    int location, slots; // a matrix takes one slot per column
} gpu_attribute;

typedef struct {
    char name[64];
    uint32_t type; // GL_FLOAT_MAT4, GL_SAMPLER_2D...
    int count, columns, rows;
    int offset[GPU_STAGES];  // byte offset in the stage's uniform buffer, or -1
    int texture[GPU_STAGES]; // texture and sampler index in the stage, or -1
} gpu_uniform;

typedef struct {
    char *msl[GPU_FUNCTIONS]; // the last one is NULL if the shader does not write depth
    int uniform_size[GPU_STAGES];
    gpu_attribute attributes[GPU_MAX_ATTRIBUTES];
    gpu_uniform uniforms[GPU_MAX_UNIFORMS];
    int attribute_count, uniform_count;
    char log[4096];
} gpu_shader;

// The caller lists the attribute locations it wants. Others are assigned from the free ones.
bool gpu_shader_translate(const char *vertex, const char *fragment,
                          const gpu_attribute *wanted, int wanted_count, gpu_shader *out);
void gpu_shader_free(gpu_shader *shader);

#ifdef __cplusplus
}
#endif
