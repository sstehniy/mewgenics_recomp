// GLSL -> SPIR-V (glslang) -> Metal shading language (SPIRV-Cross).
//
// Render targets keep OpenGL's row order, where row 0 is the bottom. The vertex stage flips Y to
// get there, so texture coordinates, gl_FragCoord and dFdy all keep their OpenGL meaning.
#include "gpu_shader.h"

#include <SDL3/SDL_opengl.h>
#include <SPIRV/GlslangToSpv.h>
#include <glslang/Public/ResourceLimits.h>
#include <glslang/Public/ShaderLang.h>
#include <spirv_msl.hpp>

#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <regex>
#include <stdexcept>
#include <string>

using namespace spirv_cross;

static std::vector<uint32_t> to_spirv(std::string source, EShLanguage stage) {
    // SPIR-V needs 3.30. The game asks for 1.50, which is a subset.
    size_t version = source.find("#version");
    if (version == std::string::npos) source.insert(0, "#version 330 core\n");
    else if (atoi(source.c_str() + version + 8) < 330)
        source.replace(version, source.find('\n', version) - version, "#version 330 core");
    // The game uses "sampler" and "vertex" as names. They are keywords in Vulkan GLSL and in Metal.
    source = std::regex_replace(source, std::regex("\\b(sampler|vertex)\\b"), "$1_");

    // The relaxed rules gather plain uniforms into one block, as Metal needs.
    glslang::TShader shader(stage);
    const char *text = source.c_str();
    shader.setStrings(&text, 1);
    shader.setEnvInput(glslang::EShSourceGlsl, stage, glslang::EShClientVulkan, 100);
    shader.setEnvInputVulkanRulesRelaxed();
    shader.setEnvClient(glslang::EShClientVulkan, glslang::EShTargetVulkan_1_1);
    shader.setEnvTarget(glslang::EShTargetSpv, glslang::EShTargetSpv_1_3);
    shader.setGlobalUniformBlockName("gpu_uniforms");
    shader.setAutoMapLocations(true);
    shader.setAutoMapBindings(true);
    auto messages = EShMessages(EShMsgSpvRules | EShMsgVulkanRules);
    if (!shader.parse(GetDefaultResources(), 330, ECoreProfile, false, false, messages))
        throw std::runtime_error(shader.getInfoLog());
    glslang::TProgram program;
    program.addShader(&shader);
    if (!program.link(messages) || !program.mapIO()) throw std::runtime_error(program.getInfoLog());
    std::vector<uint32_t> spirv;
    glslang::GlslangToSpv(*program.getIntermediate(stage), spirv);
    return spirv;
}

static int location_count(const Compiler &compiler, const SPIRType &type) {
    int slots = 0;
    if (type.basetype == SPIRType::Struct)
        for (auto member : type.member_types) slots += location_count(compiler, compiler.get_type(member));
    else slots = type.columns;
    for (auto length : type.array) slots *= length;
    return slots;
}

static uint32_t gl_type(const SPIRType &type) {
    if (type.basetype == SPIRType::SampledImage) {
        if (type.image.dim == spv::DimBuffer) return GL_SAMPLER_BUFFER;
        if (type.image.dim == spv::Dim2D) return type.image.arrayed ? GL_SAMPLER_2D_ARRAY : GL_SAMPLER_2D;
    }
    if (type.basetype == SPIRType::Float && type.columns > 1) {
        static const uint32_t matrices[3][3] = {
            {GL_FLOAT_MAT2, GL_FLOAT_MAT2x3, GL_FLOAT_MAT2x4},
            {GL_FLOAT_MAT3x2, GL_FLOAT_MAT3, GL_FLOAT_MAT3x4},
            {GL_FLOAT_MAT4x2, GL_FLOAT_MAT4x3, GL_FLOAT_MAT4}};
        return matrices[type.columns - 2][type.vecsize - 2];
    }
    int size = type.vecsize;
    switch (type.basetype) {
    case SPIRType::Float: return size == 1 ? GL_FLOAT : GL_FLOAT_VEC2 + size - 2;
    case SPIRType::Int: return size == 1 ? GL_INT : GL_INT_VEC2 + size - 2;
    // Bools are stored as uints. glUniform1i sets either kind.
    case SPIRType::UInt: return size == 1 ? GL_UNSIGNED_INT : GL_UNSIGNED_INT_VEC2 + size - 2;
    default: throw std::runtime_error("unsupported uniform type");
    }
}

template <size_t N> static void copy_name(char (&to)[N], const std::string &name) {
    if (name.size() >= N) throw std::runtime_error("name is too long: " + name);
    memcpy(to, name.c_str(), name.size() + 1);
}

static gpu_uniform &find_uniform(gpu_shader *out, const std::string &name, const SPIRType &type) {
    uint32_t gl = gl_type(type);
    for (int i = 0; i < out->uniform_count; i++) {
        gpu_uniform &u = out->uniforms[i];
        if (name != u.name) continue;
        if (u.type != gl) throw std::runtime_error("uniform types differ between stages: " + name);
        return u;
    }
    if (out->uniform_count == GPU_MAX_UNIFORMS) throw std::runtime_error("too many uniforms");
    gpu_uniform &u = out->uniforms[out->uniform_count++];
    copy_name(u.name, name);
    u.type = gl;
    u.count = type.array.empty() ? 1 : type.array[0];
    u.columns = type.columns;
    u.rows = type.vecsize;
    for (int stage = 0; stage < GPU_STAGES; stage++) u.offset[stage] = u.texture[stage] = -1;
    return u;
}

static void bind(CompilerMSL &msl, spv::ExecutionModel model, ID id, uint32_t binding,
                 uint32_t buffer, uint32_t texture) {
    msl.set_decoration(id, spv::DecorationDescriptorSet, 0);
    msl.set_decoration(id, spv::DecorationBinding, binding);
    MSLResourceBinding resource;
    resource.stage = model;
    resource.binding = binding;
    resource.count = 1;
    resource.msl_buffer = buffer;
    resource.msl_texture = resource.msl_sampler = texture;
    msl.add_msl_resource_binding(resource);
}

static void reflect_uniforms(CompilerMSL &msl, const ShaderResources &resources,
                             spv::ExecutionModel model, int stage, gpu_shader *out) {
    if (!resources.storage_buffers.empty()) throw std::runtime_error("storage buffers are not supported");
    if (resources.uniform_buffers.size() > 1) throw std::runtime_error("uniform blocks are not supported");
    for (auto &block : resources.uniform_buffers) {
        bind(msl, model, block.id, 0, GPU_UNIFORM_BUFFER, 0);
        const SPIRType &type = msl.get_type(block.base_type_id);
        out->uniform_size[stage] = int((msl.get_declared_struct_size(type) + 15) & ~size_t(15));
        for (auto &range : msl.get_active_buffer_ranges(block.id)) {
            std::string name = msl.get_member_name(block.base_type_id, range.index);
            find_uniform(out, name, msl.get_type(type.member_types[range.index])).offset[stage] = int(range.offset);
        }
    }
    uint32_t next = 0;
    for (auto &image : resources.sampled_images) {
        bind(msl, model, image.id, next + 1, 0, next);
        find_uniform(out, msl.get_name(image.id), msl.get_type(image.type_id)).texture[stage] = int(next);
        next++;
    }
}

static void place_attributes(CompilerMSL &msl, const ShaderResources &resources,
                             const gpu_attribute *wanted, int wanted_count, gpu_shader *out) {
    uint32_t used = 0;
    auto place = [&](const Resource &input, int location, int slots) {
        if (location + slots > GPU_MAX_ATTRIBUTES) throw std::runtime_error("too many vertex attributes");
        used |= ((1u << slots) - 1) << location;
        msl.set_decoration(input.id, spv::DecorationLocation, location);
        gpu_attribute &attribute = out->attributes[out->attribute_count++];
        copy_name(attribute.name, msl.get_name(input.id));
        attribute.location = location;
        attribute.slots = slots;
    };
    std::vector<const Resource *> rest;
    for (auto &input : resources.stage_inputs) {
        const gpu_attribute *match = nullptr;
        for (int i = 0; i < wanted_count; i++)
            if (msl.get_name(input.id) == wanted[i].name) match = &wanted[i];
        if (match) place(input, match->location, location_count(msl, msl.get_type(input.type_id)));
        else rest.push_back(&input);
    }
    for (auto input : rest) {
        int slots = location_count(msl, msl.get_type(input->type_id)), location = 0;
        while (used & (((1u << slots) - 1) << location)) location++;
        place(*input, location, slots);
    }
}

static char *finish(CompilerMSL &msl, bool depth = true) {
    CompilerGLSL::Options common = msl.get_common_options();
    common.vertex.fixup_clipspace = true;
    common.vertex.flip_vert_y = true;
    msl.set_common_options(common);
    CompilerMSL::Options options = msl.get_msl_options();
    options.set_msl_version(2, 3);
    options.texture_buffer_native = true;
    options.enable_point_size_builtin = false;
    options.enable_frag_depth_builtin = depth;
    msl.set_msl_options(options);
    return strdup(msl.compile().c_str());
}

using Locations = std::map<std::string, int>;

static Locations translate_vertex(const std::vector<uint32_t> &spirv, const gpu_attribute *wanted, int wanted_count,
                                  gpu_shader *out) {
    CompilerMSL msl(spirv);
    auto active = msl.get_active_interface_variables();
    ShaderResources resources = msl.get_shader_resources(active);
    reflect_uniforms(msl, resources, spv::ExecutionModelVertex, GPU_VERTEX, out);
    place_attributes(msl, resources, wanted, wanted_count, out);
    Locations varyings;
    int next = 0;
    for (auto &output : msl.get_shader_resources().stage_outputs) {
        varyings[msl.get_name(output.id)] = next;
        msl.set_decoration(output.id, spv::DecorationLocation, next);
        next += location_count(msl, msl.get_type(output.type_id));
    }
    msl.set_enabled_interface_variables(std::move(active));
    out->msl[GPU_VERTEX] = finish(msl);
    return varyings;
}

// Matches the stages by name, as OpenGL does.
static char *translate_fragment(const std::vector<uint32_t> &spirv, const Locations &varyings, bool depth, gpu_shader *out) {
    CompilerMSL msl(spirv);
    auto active = msl.get_active_interface_variables();
    ShaderResources resources = msl.get_shader_resources(active);
    reflect_uniforms(msl, resources, spv::ExecutionModelFragment, GPU_FRAGMENT, out);
    for (auto &input : resources.stage_inputs) {
        auto match = varyings.find(msl.get_name(input.id));
        if (match == varyings.end())
            throw std::runtime_error("the vertex shader does not write " + msl.get_name(input.id));
        msl.set_decoration(input.id, spv::DecorationLocation, match->second);
        // A local variable with the same name confuses SPIRV-Cross.
        msl.set_name(input.id, "varying_" + std::to_string(match->second));
    }
    if (resources.stage_outputs.size() > 1) throw std::runtime_error("only one color output is supported");
    for (auto &output : resources.stage_outputs) msl.set_decoration(output.id, spv::DecorationLocation, 0);
    msl.set_enabled_interface_variables(std::move(active));
    return finish(msl, depth);
}

bool gpu_shader_translate(const char *vertex, const char *fragment,
                          const gpu_attribute *wanted, int wanted_count, gpu_shader *out) {
    static std::once_flag once;
    std::call_once(once, [] { glslang::InitializeProcess(); });
    *out = {};
    try {
        Locations varyings = translate_vertex(to_spirv(vertex, EShLangVertex), wanted, wanted_count, out);
        auto spirv = to_spirv(fragment, EShLangFragment);
        out->msl[GPU_FRAGMENT] = translate_fragment(spirv, varyings, true, out);
        if (strstr(out->msl[GPU_FRAGMENT], "[[depth("))
            out->msl[GPU_FRAGMENT_NO_DEPTH] = translate_fragment(spirv, varyings, false, out);
        return true;
    } catch (const std::exception &error) {
        gpu_shader_free(out);
        snprintf(out->log, sizeof out->log, "%s", error.what());
        return false;
    }
}

void gpu_shader_free(gpu_shader *shader) {
    for (char *&msl : shader->msl) {
        free(msl);
        msl = nullptr;
    }
}
