// Metal renderer for the graphics calls that Mewgenics makes.
//
// The game speaks a small part of OpenGL 3.3: about 90 functions, one color target, no culling and
// a fixed depth test. This file implements that part on Metal and logs anything outside it.
//
// - Row 0 of every texture is OpenGL's bottom row. See gpu_shader.cpp. Only gpu_present() flips.
// - Buffers that the GPU may still read are replaced instead of overwritten.
// - Texture uploads go through staging memory, so they stay in order with the draws.
#include "gpu.h"
#include "gpu_shader.h"

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <SDL3/SDL_metal.h>
#include <simd/simd.h>
#include <SDL3/SDL_opengl.h>

#include <atomic>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

extern "C" void w64_log(const char *format, ...);

static int problems;
__attribute__((format(printf, 1, 2))) static void problem(const char *format, ...) {
    static std::set<std::string> seen;
    char text[1024];
    va_list args;
    va_start(args, format);
    vsnprintf(text, sizeof text, format, args);
    va_end(args);
    if (!seen.insert(text).second) return;
    problems++;
    w64_log("[gpu] PROBLEM: %s", text);
}
int gpu_problem_count(void) { return problems; }

// ---------------------------------------------------------------------------- device and commands

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLCommandBuffer> commands;
static id<MTLRenderCommandEncoder> pass;
static id<MTLBlitCommandEncoder> copy;
static uint64_t serial = 1; // of the command buffer being recorded
static std::atomic<uint64_t> finished;
static size_t staged;       // bytes of staging memory in this command buffer
static uint64_t frame;

static id<MTLCommandBuffer> record() {
    if (!commands) @autoreleasepool { commands = [queue commandBuffer]; }
    return commands;
}
static void end_pass() {
    [pass endEncoding];
    pass = nil;
}
static void end_encoders() {
    end_pass();
    [copy endEncoding];
    copy = nil;
}
static id<MTLBlitCommandEncoder> begin_copy() {
    end_pass();
    if (!copy) @autoreleasepool { copy = [record() blitCommandEncoder]; }
    return copy;
}
static id<MTLCommandBuffer> submit() {
    end_encoders();
    id<MTLCommandBuffer> submitted = commands;
    if (!submitted) return nil;
    uint64_t done = serial++;
    @autoreleasepool {
        [submitted addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            if (buffer.error) w64_log("[gpu] PROBLEM: %s", buffer.error.description.UTF8String);
            finished.store(done, std::memory_order_release);
        }];
        [submitted commit];
    }
    commands = nil;
    staged = 0;
    return submitted;
}
static bool in_use(uint64_t last) { return last > finished.load(std::memory_order_acquire); }

// ---------------------------------------------------------------------------- memory

struct Storage {
    id<MTLBuffer> buffer;
    uint64_t used = 0; // serial of the last command buffer that reads it
    uint64_t retired = 0;
};
static std::multimap<size_t, Storage> pool;

static Storage take_storage(size_t size) {
    size_t capacity = 256;
    while (capacity < size) capacity *= 2;
    auto range = pool.equal_range(capacity);
    for (auto it = range.first; it != range.second; ++it) {
        if (in_use(it->second.used)) continue;
        Storage storage = it->second;
        pool.erase(it);
        return storage;
    }
    Storage storage;
    storage.buffer = [device newBufferWithLength:capacity options:MTLResourceStorageModeShared];
    return storage;
}
static void retire(Storage &storage) {
    if (storage.buffer) {
        storage.retired = frame;
        pool.emplace(storage.buffer.length, storage);
    }
    storage = {};
}
static void trim_pool() {
    for (auto it = pool.begin(); it != pool.end();)
        it = frame - it->second.retired > 240 && !in_use(it->second.used) ? pool.erase(it) : std::next(it);
}

struct Slice {
    id<MTLBuffer> buffer;
    size_t offset;
    uint8_t *data;
};
// Short-lived memory for the current command buffer.
static Slice stream(size_t size) {
    static Storage chunk;
    static size_t used;
    used = (used + 255) & ~size_t(255);
    if (!chunk.buffer || used + size > chunk.buffer.length || (chunk.used != serial && in_use(chunk.used))) {
        retire(chunk);
        chunk = take_storage(MAX(size, size_t(1) << 20));
        used = 0;
    } else if (chunk.used != serial) used = 0;
    record();
    chunk.used = serial;
    Slice slice = {chunk.buffer, used, (uint8_t *)chunk.buffer.contents + used};
    used += size;
    return slice;
}

// ---------------------------------------------------------------------------- objects

template <class T> struct Table {
    std::vector<std::unique_ptr<T>> items = std::vector<std::unique_ptr<T>>(1);
    GLuint add() {
        for (GLuint i = 1; i < items.size(); i++)
            if (!items[i]) { items[i] = std::make_unique<T>(); return i; }
        items.push_back(std::make_unique<T>());
        return GLuint(items.size() - 1);
    }
    T *get(GLuint name) { return name < items.size() ? items[name].get() : nullptr; }
    void remove(GLuint name) { if (name && name < items.size()) items[name].reset(); }
};

struct Buffer {
    Storage storage;
    size_t size = 0;
    ~Buffer() { retire(storage); }
};
struct Level { int width = 0, height = 0, depth = 0; };
struct Texture {
    GLenum target = 0;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    bool opaque = false; // RGB, stored as RGBA with alpha 1
    Level levels[15];
    id<MTLTexture> texture;
    GLenum min = GL_NEAREST_MIPMAP_LINEAR, mag = GL_LINEAR, wrap_s = GL_REPEAT, wrap_t = GL_REPEAT;
    int max_level = 1000;
    id<MTLSamplerState> sampler;
    GLuint buffer = 0; // for GL_TEXTURE_BUFFER
    id<MTLBuffer> viewed;
    size_t viewed_size = 0;
};
struct Renderbuffer { id<MTLTexture> texture; };
struct Attachment {
    GLuint name = 0;
    bool renderbuffer = false;
    int level = 0;
};
struct Framebuffer { Attachment color, depth, stencil; };
struct Attribute {
    bool enabled = false;
    MTLVertexFormat format = MTLVertexFormatInvalid;
    int stride = 0, size = 0;
    size_t offset = 0;
    GLuint buffer = 0, divisor = 0;
};
struct VertexArray {
    Attribute attributes[GPU_MAX_ATTRIBUTES];
    GLuint indices = 0;
};
struct Shader { GLenum type; std::string source; };

struct PipelineKey {
    struct { uint8_t format, divisor; uint16_t stride; } attributes[GPU_MAX_ATTRIBUTES];
    uint16_t color, depth, stencil;
    uint8_t samples, mask, blend, equation_rgb, equation_alpha, from_rgb, to_rgb, from_alpha, to_alpha;
    uint8_t unused[1];
    bool operator==(const PipelineKey &other) const { return !memcmp(this, &other, sizeof *this); }
};
static_assert(std::has_unique_object_representations_v<PipelineKey>);
struct PipelineHash {
    size_t operator()(const PipelineKey &key) const {
        return std::hash<std::string_view>()({(const char *)&key, sizeof key});
    }
};
struct Program {
    GLuint shaders[GPU_STAGES] = {};
    std::vector<gpu_attribute> wanted;
    bool linked = false;
    std::string log;
    gpu_shader shader = {};
    id<MTLFunction> functions[GPU_FUNCTIONS];
    std::vector<uint8_t> uniforms[GPU_STAGES];
    std::vector<int> locations; // first location of each uniform
    std::vector<GLint> units;   // texture unit at each location
    std::unordered_map<PipelineKey, id<MTLRenderPipelineState>, PipelineHash> pipelines;
};

static Table<Buffer> buffers;
static Table<Texture> textures;
static Table<Renderbuffer> renderbuffers;
static Table<Framebuffer> framebuffers;
static Table<VertexArray> vertex_arrays;
static Table<Shader> shaders;
static Table<Program> programs;

// ---------------------------------------------------------------------------- state

enum { UNITS = 32 };
static struct {
    GLuint array_buffer, unpack_buffer, texture_buffer;
    GLuint active, flat[UNITS], layered[UNITS], buffered[UNITS];
    GLuint draw, read, renderbuffer, vertex_array, program;
    float clear[4];
    bool blend, depth_test, stencil_test, scissor_test, wireframe;
    bool depth_write = true;
    uint8_t mask = MTLColorWriteMaskAll;
    GLenum equation_rgb = GL_FUNC_ADD, equation_alpha = GL_FUNC_ADD;
    GLenum from_rgb = GL_ONE, to_rgb = GL_ZERO, from_alpha = GL_ONE, to_alpha = GL_ZERO;
    GLenum stencil_func = GL_ALWAYS, stencil_fail = GL_KEEP, depth_fail = GL_KEEP, stencil_pass = GL_KEEP;
    GLint stencil_ref;
    GLuint stencil_read = ~0u, stencil_write = ~0u;
    GLint viewport[4], scissor[4];
    int unpack_alignment = 4, unpack_row;
} gl;

// Name 0 is a real texture in OpenGL, one per target. The game attaches the bitmap_atlas_info buffer
// to it, by leaving out a bind, and then reads it from there.
static Texture default_textures[3];
static Texture *find_texture(GLenum target, GLuint name) {
    if (name) return textures.get(name);
    Texture &t = default_textures[target == GL_TEXTURE_2D ? 0 : target == GL_TEXTURE_2D_ARRAY ? 1 : 2];
    t.target = target;
    return &t;
}

static VertexArray default_vertex_array;
static VertexArray &vertex_array() {
    VertexArray *array = vertex_arrays.get(gl.vertex_array);
    return array ? *array : default_vertex_array;
}

static SDL_Window *window;
static SDL_MetalView view;
static CAMetalLayer *layer;
static id<MTLTexture> screen; // framebuffer 0
static bool vsync = true;

// ---------------------------------------------------------------------------- formats

static int format_bytes(MTLPixelFormat format) { // per pixel, or per 4x4 block
    switch (format) {
    case MTLPixelFormatR8Unorm: return 1;
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: return 2;
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatRG16Float: case MTLPixelFormatR32Float: return 4;
    case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float: case MTLPixelFormatBC1_RGBA: return 8;
    case MTLPixelFormatRGBA32Float: case MTLPixelFormatBC2_RGBA: case MTLPixelFormatBC3_RGBA: return 16;
    default: return 0;
    }
}
static bool compressed(MTLPixelFormat format) {
    return format == MTLPixelFormatBC1_RGBA || format == MTLPixelFormatBC2_RGBA || format == MTLPixelFormatBC3_RGBA;
}
static MTLPixelFormat pixel_format(GLenum internal, GLenum type) {
    switch (internal) {
    case GL_RED: return type == GL_FLOAT ? MTLPixelFormatR32Float : MTLPixelFormatR8Unorm;
    case GL_R8: return MTLPixelFormatR8Unorm;
    case GL_RG: case GL_RG8: return MTLPixelFormatRG8Unorm;
    case GL_RGB: case GL_RGB8: case GL_RGBA: case GL_RGBA8: return MTLPixelFormatRGBA8Unorm;
    case GL_SRGB8_ALPHA8: return MTLPixelFormatRGBA8Unorm_sRGB;
    case GL_R16F: return MTLPixelFormatR16Float;
    case GL_RG16F: return MTLPixelFormatRG16Float;
    case GL_RGB16F: case GL_RGBA16F: return MTLPixelFormatRGBA16Float;
    case GL_R32F: return MTLPixelFormatR32Float;
    case GL_RG32F: return MTLPixelFormatRG32Float;
    case GL_RGB32F: case GL_RGBA32F: return MTLPixelFormatRGBA32Float;
    case GL_COMPRESSED_RGBA_S3TC_DXT1_EXT: return MTLPixelFormatBC1_RGBA;
    case GL_COMPRESSED_RGBA_S3TC_DXT3_EXT: return MTLPixelFormatBC2_RGBA;
    case GL_COMPRESSED_RGBA_S3TC_DXT5_EXT: return MTLPixelFormatBC3_RGBA;
    case GL_DEPTH_COMPONENT: case GL_DEPTH_COMPONENT16: case GL_DEPTH_COMPONENT24: case GL_DEPTH_COMPONENT32:
    case GL_DEPTH_COMPONENT32F: return MTLPixelFormatDepth32Float;
    case GL_DEPTH_STENCIL: case GL_DEPTH24_STENCIL8: case GL_DEPTH32F_STENCIL8:
        return MTLPixelFormatDepth32Float_Stencil8;
    case GL_STENCIL_INDEX8: return MTLPixelFormatStencil8;
    }
    problem("texture format %#x", internal);
    return MTLPixelFormatInvalid;
}
static bool has_depth(MTLPixelFormat format) {
    return format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth32Float_Stencil8;
}
static bool has_stencil(MTLPixelFormat format) {
    return format == MTLPixelFormatStencil8 || format == MTLPixelFormatDepth32Float_Stencil8;
}

static int channels(GLenum format) {
    switch (format) {
    case GL_RED: return 1;
    case GL_RG: return 2;
    case GL_RGB: case GL_BGR: return 3;
    case GL_RGBA: case GL_BGRA: return 4;
    default: return 0;
    }
}
static int type_bytes(GLenum type) {
    switch (type) {
    case GL_UNSIGNED_BYTE: case GL_UNSIGNED_INT_8_8_8_8_REV: return 1;
    case GL_HALF_FLOAT: return 2;
    case GL_FLOAT: return 4;
    default: return 0;
    }
}
template <class From, class To>
static void convert(const From *from, int from_channels, To *to, int to_channels, int count, To one) {
    for (int i = 0; i < count; i++, from += from_channels, to += to_channels)
        for (int c = 0; c < to_channels; c++) to[c] = c < from_channels ? To(from[c]) : c == 3 ? one : To(0);
}
static bool convert_row(const uint8_t *from, GLenum format, GLenum type, uint8_t *to, MTLPixelFormat target, int count) {
    int from_channels = channels(format), bytes = format_bytes(target), to_channels = 0, to_type = 0;
    switch (target) {
    case MTLPixelFormatR8Unorm: case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: to_type = 1; break;
    case MTLPixelFormatR16Float: case MTLPixelFormatRG16Float: case MTLPixelFormatRGBA16Float: to_type = 2; break;
    case MTLPixelFormatR32Float: case MTLPixelFormatRG32Float: case MTLPixelFormatRGBA32Float: to_type = 4; break;
    default: return false;
    }
    to_channels = bytes / to_type;
    int from_type = type_bytes(type);
    if (from_type == 1 && to_type == 1) {
        if (from_channels == to_channels) memcpy(to, from, size_t(count) * bytes);
        else convert(from, from_channels, to, to_channels, count, uint8_t(255));
        if ((format == GL_BGRA || format == GL_BGR) && to_channels == 4)
            for (int i = 0; i < count; i++) std::swap(to[4 * i], to[4 * i + 2]);
        return true;
    }
    if (from_type == to_type && from_channels == to_channels) memcpy(to, from, size_t(count) * bytes);
    else if (from_type == 4 && to_type == 2) convert((const float *)from, from_channels, (__fp16 *)to, to_channels, count, __fp16(1));
    else if (from_type == 4 && to_type == 4) convert((const float *)from, from_channels, (float *)to, to_channels, count, 1.0f);
    else if (from_type == 2 && to_type == 2) convert((const __fp16 *)from, from_channels, (__fp16 *)to, to_channels, count, __fp16(1));
    else return false;
    return true;
}

// ---------------------------------------------------------------------------- textures

static MTLTextureType texture_type(GLenum target) {
    return target == GL_TEXTURE_2D_ARRAY ? MTLTextureType2DArray : MTLTextureType2D;
}
static int level_count(const Texture &t) {
    int count = 0;
    for (int w = t.levels[0].width, h = t.levels[0].height; count < 15; count++, w = MAX(w / 2, 1), h = MAX(h / 2, 1)) {
        const Level &level = t.levels[count];
        if (!level.width || level.width != w || level.height != h || level.depth != t.levels[0].depth) break;
        if (w == 1 && h == 1) return count + 1;
    }
    return count;
}
// Creates the Metal texture once the game has described it, and again if it later adds mipmaps.
static id<MTLTexture> realize(Texture &t) {
    int count = level_count(t);
    if (!count || t.format == MTLPixelFormatInvalid) return nil;
    const Level &base = t.levels[0];
    if (t.texture && int(t.texture.mipmapLevelCount) >= count) return t.texture;
    @autoreleasepool {
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = texture_type(t.target);
        d.pixelFormat = t.format;
        d.width = base.width;
        d.height = base.height;
        d.arrayLength = t.target == GL_TEXTURE_2D_ARRAY ? base.depth : 1;
        d.mipmapLevelCount = count;
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | (compressed(t.format) ? 0 : MTLTextureUsageRenderTarget);
        id<MTLTexture> made = [device newTextureWithDescriptor:d];
        if (!made) problem("cannot create a %dx%dx%d texture", base.width, base.height, base.depth);
        if (t.texture && made)
            [begin_copy() copyFromTexture:t.texture sourceSlice:0 sourceLevel:0 toTexture:made destinationSlice:0
                         destinationLevel:0 sliceCount:d.arrayLength levelCount:t.texture.mipmapLevelCount];
        return t.texture = made;
    }
}
static void define_level(Texture &t, int level, GLenum internal, GLenum type, int w, int h, int d) {
    if (level < 0 || level >= 15) return problem("texture level %d", level);
    MTLPixelFormat format = pixel_format(internal, type);
    Level next = {w, h, d}, &old = t.levels[level];
    if (level == 0 && (t.format != format || memcmp(&old, &next, sizeof next))) {
        for (auto &each : t.levels) each = {};
        t.texture = nil;
        t.format = format;
        t.opaque = internal == GL_RGB || internal == GL_RGB8 || internal == GL_RGB16F || internal == GL_RGB32F;
    } else if (t.format != format) return problem("texture levels with different formats");
    old = next;
}
static const uint8_t *unpack_source(const void *data) {
    Buffer *b = buffers.get(gl.unpack_buffer);
    return b ? (const uint8_t *)b->storage.buffer.contents + (uintptr_t)data : (const uint8_t *)data;
}
static void upload(Texture &t, int level, int x, int y, int z, int w, int h, int d, GLenum format, GLenum type, const void *data) {
    id<MTLTexture> texture = realize(t);
    if (!texture || w <= 0 || h <= 0 || d <= 0) return;
    if (level >= int(texture.mipmapLevelCount)) return problem("upload to missing texture level %d", level);
    const uint8_t *source = unpack_source(data);
    bool blocks = compressed(t.format);
    int rows = blocks ? (h + 3) / 4 : h, columns = blocks ? (w + 3) / 4 : w;
    size_t row = size_t(columns) * format_bytes(t.format), size = row * rows * d, source_row = row;
    if (!blocks) {
        size_t pixel = channels(format) * type_bytes(type);
        if (!pixel) return problem("upload format %#x type %#x", format, type);
        source_row = (pixel * (gl.unpack_row ? gl.unpack_row : w) + gl.unpack_alignment - 1) / gl.unpack_alignment * gl.unpack_alignment;
    }
    Slice slice = stream(size);
    for (int i = 0; i < rows * d; i++) {
        uint8_t *to = slice.data + row * i;
        const uint8_t *from = source + source_row * i;
        if (blocks) memcpy(to, from, row);
        else if (!convert_row(from, format, type, to, t.format, w))
            return problem("upload of format %#x type %#x to Metal format %d", format, type, int(t.format));
    }
    id<MTLBlitCommandEncoder> encoder = begin_copy();
    for (int i = 0; i < d; i++)
        [encoder copyFromBuffer:slice.buffer sourceOffset:slice.offset + row * rows * i sourceBytesPerRow:row
            sourceBytesPerImage:row * rows sourceSize:MTLSizeMake(w, h, 1) toTexture:texture
            destinationSlice:z + i destinationLevel:level destinationOrigin:MTLOriginMake(x, y, 0)];
    if ((staged += size) > 64 << 20) submit();
}

static id<MTLSamplerState> sampler(Texture &t) {
    if (t.sampler) return t.sampler;
    static std::map<std::vector<int>, id<MTLSamplerState>> cache;
    auto &cached = cache[{int(t.min), int(t.mag), int(t.wrap_s), int(t.wrap_t), t.max_level}];
    if (cached) return t.sampler = cached;
    auto wrap = [](GLenum mode) {
        switch (mode) {
        case GL_REPEAT: return MTLSamplerAddressModeRepeat;
        case GL_MIRRORED_REPEAT: return MTLSamplerAddressModeMirrorRepeat;
        case GL_CLAMP: case GL_CLAMP_TO_EDGE: return MTLSamplerAddressModeClampToEdge;
        case GL_CLAMP_TO_BORDER: return MTLSamplerAddressModeClampToBorderColor;
        }
        problem("texture wrap mode %#x", mode);
        return MTLSamplerAddressModeClampToEdge;
    };
    @autoreleasepool {
        MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
        bool nearest = t.min == GL_NEAREST || t.min == GL_NEAREST_MIPMAP_NEAREST || t.min == GL_NEAREST_MIPMAP_LINEAR;
        d.minFilter = nearest ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
        d.magFilter = t.mag == GL_NEAREST ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
        d.mipFilter = t.min == GL_NEAREST || t.min == GL_LINEAR ? MTLSamplerMipFilterNotMipmapped
            : t.min == GL_NEAREST_MIPMAP_NEAREST || t.min == GL_LINEAR_MIPMAP_NEAREST ? MTLSamplerMipFilterNearest
            : MTLSamplerMipFilterLinear;
        d.sAddressMode = wrap(t.wrap_s);
        d.tAddressMode = wrap(t.wrap_t);
        d.lodMaxClamp = t.max_level;
        cached = [device newSamplerStateWithDescriptor:d];
    }
    return t.sampler = cached;
}

static id<MTLTexture> buffer_texture(Texture &t) {
    Buffer *b = buffers.get(t.buffer);
    if (!b || !b->size) return nil;
    b->storage.used = serial;
    if (t.texture && t.viewed == b->storage.buffer && t.viewed_size == b->size) return t.texture;
    @autoreleasepool {
        size_t pixel = format_bytes(t.format), width = (b->size / pixel + 63) / 64 * 64;
        width = MIN(width, b->storage.buffer.length / pixel);
        MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:t.format width:width
            resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
        t.texture = [b->storage.buffer newTextureWithDescriptor:d offset:0 bytesPerRow:width * pixel];
        if (!t.texture) problem("cannot create a texture from a %zu byte buffer", b->size);
    }
    t.viewed = b->storage.buffer;
    t.viewed_size = b->size;
    return t.texture;
}

// ---------------------------------------------------------------------------- render passes

struct Target {
    id<MTLTexture> color, depth, stencil;
    int color_level = 0;
    bool operator==(const Target &o) const {
        return color == o.color && depth == o.depth && stencil == o.stencil && color_level == o.color_level;
    }
    id<MTLTexture> any() const { return color ?: depth ?: stencil; }
    int width() const { return MAX(int(any().width) >> color_level, 1); }
    int height() const { return MAX(int(any().height) >> color_level, 1); }
};
static Target current; // of the open pass

static id<MTLTexture> attached(const Attachment &a) {
    if (!a.name) return nil;
    if (a.renderbuffer) {
        Renderbuffer *r = renderbuffers.get(a.name);
        return r ? r->texture : nil;
    }
    Texture *t = textures.get(a.name);
    if (t && t->opaque) problem("drawing to a texture without alpha");
    return t ? realize(*t) : nil;
}
static Target target_of(GLuint name) {
    Target t;
    Framebuffer *f = framebuffers.get(name);
    if (!f) {
        t.color = screen;
        return t;
    }
    t.color = attached(f->color);
    t.color_level = f->color.level;
    t.depth = attached(f->depth);
    t.stencil = attached(f->stencil);
    if (t.depth && !has_depth(t.depth.pixelFormat)) t.depth = nil;
    if (t.stencil && !has_stencil(t.stencil.pixelFormat)) t.stencil = nil;
    return t;
}
// Opens a pass on the target. The mask holds GL_*_BUFFER_BIT values to clear.
static bool begin_pass(const Target &target, GLbitfield clear = 0) {
    if (!target.any()) {
        problem("drawing without a target");
        return false;
    }
    if (pass && !clear && current == target) return true;
    end_encoders();
    @autoreleasepool {
        MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
        auto set = [&](MTLRenderPassAttachmentDescriptor *a, id<MTLTexture> texture, GLbitfield bit) {
            a.texture = texture;
            a.loadAction = clear & bit ? MTLLoadActionClear : MTLLoadActionLoad;
            a.storeAction = MTLStoreActionStore;
        };
        if (target.color) {
            set(d.colorAttachments[0], target.color, GL_COLOR_BUFFER_BIT);
            d.colorAttachments[0].level = target.color_level;
            d.colorAttachments[0].clearColor = MTLClearColorMake(gl.clear[0], gl.clear[1], gl.clear[2], gl.clear[3]);
        }
        if (target.depth) set(d.depthAttachment, target.depth, GL_DEPTH_BUFFER_BIT);
        if (target.stencil) set(d.stencilAttachment, target.stencil, GL_STENCIL_BUFFER_BIT);
        d.depthAttachment.clearDepth = 1;
        pass = [record() renderCommandEncoderWithDescriptor:d];
    }
    current = target;
    return pass != nil;
}
// Applies the scissor. Returns false if nothing is visible.
static bool set_scissor(int width, int height) {
    int x0 = 0, y0 = 0, x1 = width, y1 = height;
    if (gl.scissor_test) {
        x0 = MAX(x0, gl.scissor[0]);
        y0 = MAX(y0, gl.scissor[1]);
        x1 = MIN(x1, gl.scissor[0] + gl.scissor[2]);
        y1 = MIN(y1, gl.scissor[1] + gl.scissor[3]);
    }
    if (x0 >= x1 || y0 >= y1) return false;
    [pass setScissorRect:MTLScissorRect{NSUInteger(x0), NSUInteger(y0), NSUInteger(x1 - x0), NSUInteger(y1 - y0)}];
    return true;
}

// ---------------------------------------------------------------------------- built-in shaders

static NSString *const builtin_source = @R"(
#include <metal_stdlib>
using namespace metal;
struct Quad { float4 position [[position]]; float2 uv; };
vertex Quad corners(uint i [[vertex_id]], constant float4 &source [[buffer(0)]]) {
    float2 t = float2(i & 1, i >> 1);
    return {float4(t.x * 2 - 1, 1 - t.y * 2, 1, 1), mix(source.xy, source.zw, t)};
}
fragment float4 copy(Quad in [[stage_in]], texture2d<float> from [[texture(0)]], sampler s [[sampler(0)]]) {
    return from.sample(s, in.uv, level(0));
}
fragment float4 resolve(Quad in [[stage_in]], texture2d_ms<float> from [[texture(0)]]) {
    uint2 at = uint2(in.uv * float2(from.get_width(), from.get_height()));
    float4 sum = 0;
    for (uint i = 0; i < from.get_num_samples(); i++) sum += from.read(at, i);
    return sum / from.get_num_samples();
}
fragment float4 fill(Quad in [[stage_in]], constant float4 &color [[buffer(0)]]) { return color; }
)";

static id<MTLRenderPipelineState> builtin(const char *name, const Target &target, MTLColorWriteMask mask) {
    static id<MTLLibrary> library;
    static std::map<std::string, id<MTLRenderPipelineState>> cache;
    char key[96];
    snprintf(key, sizeof key, "%s %d %d %d %d %d", name, int(target.color.pixelFormat), int(target.depth.pixelFormat),
             int(target.stencil.pixelFormat), int(target.any().sampleCount), int(mask));
    auto &pipeline = cache[key];
    if (pipeline) return pipeline;
    @autoreleasepool {
        NSError *error;
        if (!library) library = [device newLibraryWithSource:builtin_source options:nil error:&error];
        if (!library) {
            problem("built-in shaders: %s", error.description.UTF8String);
            return nil;
        }
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"corners"];
        d.fragmentFunction = [library newFunctionWithName:@(name)];
        d.colorAttachments[0].pixelFormat = target.color.pixelFormat;
        d.colorAttachments[0].writeMask = mask;
        d.depthAttachmentPixelFormat = target.depth.pixelFormat;
        d.stencilAttachmentPixelFormat = target.stencil.pixelFormat;
        d.rasterSampleCount = target.any().sampleCount;
        pipeline = [device newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipeline) problem("built-in shader %s: %s", name, error.description.UTF8String);
    }
    return pipeline;
}
static void draw_quad(id<MTLRenderCommandEncoder> encoder, simd_float4 source) {
    [encoder setTriangleFillMode:MTLTriangleFillModeFill];
    [encoder setVertexBytes:&source length:sizeof source atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
static id<MTLSamplerState> plain_sampler(bool linear) {
    static Texture settings[2];
    Texture &t = settings[linear];
    t.min = t.mag = linear ? GL_LINEAR : GL_NEAREST;
    t.wrap_s = t.wrap_t = GL_CLAMP_TO_EDGE;
    return sampler(t);
}

// ---------------------------------------------------------------------------- draw state

static MTLCompareFunction compare(GLenum function) {
    if (function >= GL_NEVER && function <= GL_ALWAYS) return MTLCompareFunction(function - GL_NEVER);
    problem("compare function %#x", function);
    return MTLCompareFunctionAlways;
}
static MTLStencilOperation stencil_operation(GLenum operation) {
    switch (operation) {
    case GL_KEEP: return MTLStencilOperationKeep;
    case GL_ZERO: return MTLStencilOperationZero;
    case GL_REPLACE: return MTLStencilOperationReplace;
    case GL_INCR: return MTLStencilOperationIncrementClamp;
    case GL_DECR: return MTLStencilOperationDecrementClamp;
    case GL_INVERT: return MTLStencilOperationInvert;
    case GL_INCR_WRAP: return MTLStencilOperationIncrementWrap;
    case GL_DECR_WRAP: return MTLStencilOperationDecrementWrap;
    }
    problem("stencil operation %#x", operation);
    return MTLStencilOperationKeep;
}
struct DepthStencil {
    MTLCompareFunction depth;
    bool depth_write, stencil;
    MTLCompareFunction compare;
    MTLStencilOperation fail, depth_fail, pass;
    uint32_t read, write;
};
static id<MTLDepthStencilState> depth_stencil(const DepthStencil &s) {
    static std::map<std::vector<uint32_t>, id<MTLDepthStencilState>> cache;
    auto &state = cache[{uint32_t(s.depth), s.depth_write, s.stencil, uint32_t(s.compare), uint32_t(s.fail),
                         uint32_t(s.depth_fail), uint32_t(s.pass), s.read, s.write}];
    if (state) return state;
    @autoreleasepool {
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = s.depth;
        d.depthWriteEnabled = s.depth_write;
        if (s.stencil) {
            MTLStencilDescriptor *face = [MTLStencilDescriptor new];
            face.stencilCompareFunction = s.compare;
            face.stencilFailureOperation = s.fail;
            face.depthFailureOperation = s.depth_fail;
            face.depthStencilPassOperation = s.pass;
            face.readMask = s.read;
            face.writeMask = s.write;
            d.frontFaceStencil = d.backFaceStencil = face;
        }
        return state = [device newDepthStencilStateWithDescriptor:d];
    }
}
static MTLBlendFactor blend_factor(GLenum factor) {
    switch (factor) {
    case GL_ZERO: return MTLBlendFactorZero;
    case GL_ONE: return MTLBlendFactorOne;
    case GL_SRC_COLOR: return MTLBlendFactorSourceColor;
    case GL_ONE_MINUS_SRC_COLOR: return MTLBlendFactorOneMinusSourceColor;
    case GL_SRC_ALPHA: return MTLBlendFactorSourceAlpha;
    case GL_ONE_MINUS_SRC_ALPHA: return MTLBlendFactorOneMinusSourceAlpha;
    case GL_DST_COLOR: return MTLBlendFactorDestinationColor;
    case GL_ONE_MINUS_DST_COLOR: return MTLBlendFactorOneMinusDestinationColor;
    case GL_DST_ALPHA: return MTLBlendFactorDestinationAlpha;
    case GL_ONE_MINUS_DST_ALPHA: return MTLBlendFactorOneMinusDestinationAlpha;
    case GL_SRC_ALPHA_SATURATE: return MTLBlendFactorSourceAlphaSaturated;
    }
    problem("blend factor %#x", factor);
    return MTLBlendFactorOne;
}
static MTLBlendOperation blend_operation(GLenum equation) {
    switch (equation) {
    case GL_FUNC_ADD: return MTLBlendOperationAdd;
    case GL_FUNC_SUBTRACT: return MTLBlendOperationSubtract;
    case GL_FUNC_REVERSE_SUBTRACT: return MTLBlendOperationReverseSubtract;
    case GL_MIN: return MTLBlendOperationMin;
    case GL_MAX: return MTLBlendOperationMax;
    }
    problem("blend equation %#x", equation);
    return MTLBlendOperationAdd;
}

static id<MTLRenderPipelineState> pipeline(Program &p, const VertexArray &array, const Target &target) {
    PipelineKey key = {};
    for (int i = 0; i < p.shader.attribute_count; i++) {
        const gpu_attribute &a = p.shader.attributes[i];
        for (int slot = a.location; slot < a.location + a.slots; slot++) {
            const Attribute &from = array.attributes[slot];
            if (from.enabled) key.attributes[slot] = {uint8_t(from.format), uint8_t(from.divisor), uint16_t(from.stride)};
            else key.attributes[slot] = {uint8_t(MTLVertexFormatFloat4), 255, 0}; // constant value
        }
    }
    key.color = target.color.pixelFormat;
    key.depth = target.depth.pixelFormat;
    key.stencil = target.stencil.pixelFormat;
    key.samples = target.any().sampleCount;
    key.mask = gl.mask;
    if (gl.blend) {
        key.blend = 1;
        key.equation_rgb = blend_operation(gl.equation_rgb);
        key.equation_alpha = blend_operation(gl.equation_alpha);
        key.from_rgb = blend_factor(gl.from_rgb);
        key.to_rgb = blend_factor(gl.to_rgb);
        key.from_alpha = blend_factor(gl.from_alpha);
        key.to_alpha = blend_factor(gl.to_alpha);
    }
    auto &state = p.pipelines[key];
    if (state) return state;
    @autoreleasepool {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = p.functions[GPU_VERTEX];
        bool no_depth = !key.depth && p.functions[GPU_FRAGMENT_NO_DEPTH];
        d.fragmentFunction = p.functions[no_depth ? GPU_FRAGMENT_NO_DEPTH : GPU_FRAGMENT];
        for (int slot = 0; slot < GPU_MAX_ATTRIBUTES; slot++) {
            auto &a = key.attributes[slot];
            if (!a.format) continue;
            d.vertexDescriptor.attributes[slot].format = MTLVertexFormat(a.format);
            d.vertexDescriptor.attributes[slot].bufferIndex = GPU_ATTRIBUTE_BUFFER + slot;
            MTLVertexBufferLayoutDescriptor *layout = d.vertexDescriptor.layouts[GPU_ATTRIBUTE_BUFFER + slot];
            layout.stride = a.divisor == 255 ? 16 : a.stride;
            layout.stepFunction = a.divisor == 255 ? MTLVertexStepFunctionConstant
                : a.divisor ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionPerVertex;
            layout.stepRate = a.divisor == 255 ? 0 : MAX(int(a.divisor), 1);
        }
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
        c.pixelFormat = MTLPixelFormat(key.color);
        c.writeMask = key.mask;
        if (key.blend) {
            c.blendingEnabled = YES;
            c.rgbBlendOperation = MTLBlendOperation(key.equation_rgb);
            c.alphaBlendOperation = MTLBlendOperation(key.equation_alpha);
            c.sourceRGBBlendFactor = MTLBlendFactor(key.from_rgb);
            c.destinationRGBBlendFactor = MTLBlendFactor(key.to_rgb);
            c.sourceAlphaBlendFactor = MTLBlendFactor(key.from_alpha);
            c.destinationAlphaBlendFactor = MTLBlendFactor(key.to_alpha);
        }
        d.depthAttachmentPixelFormat = MTLPixelFormat(key.depth);
        d.stencilAttachmentPixelFormat = MTLPixelFormat(key.stencil);
        d.rasterSampleCount = key.samples;
        NSError *error;
        state = [device newRenderPipelineStateWithDescriptor:d error:&error];
        if (!state) problem("pipeline: %s", error.description.UTF8String);
    }
    return state;
}

static void bind_bytes(int stage, const void *bytes, size_t size, int index) {
    if (size <= 4096) {
        if (stage == GPU_VERTEX) [pass setVertexBytes:bytes length:size atIndex:index];
        else [pass setFragmentBytes:bytes length:size atIndex:index];
        return;
    }
    Slice slice = stream(size);
    memcpy(slice.data, bytes, size);
    if (stage == GPU_VERTEX) [pass setVertexBuffer:slice.buffer offset:slice.offset atIndex:index];
    else [pass setFragmentBuffer:slice.buffer offset:slice.offset atIndex:index];
}

static Texture *unit_texture(GLenum type, int unit) {
    if (unit < 0 || unit >= UNITS) return nullptr;
    if (type == GL_SAMPLER_2D_ARRAY) return find_texture(GL_TEXTURE_2D_ARRAY, gl.layered[unit]);
    if (type == GL_SAMPLER_BUFFER) return find_texture(GL_TEXTURE_BUFFER, gl.buffered[unit]);
    return find_texture(GL_TEXTURE_2D, gl.flat[unit]);
}
// OpenGL returns opaque black for a texture that was never filled in.
static id<MTLTexture> black_texture(GLenum type) {
    static Texture made[3];
    Texture &t = made[type == GL_SAMPLER_2D_ARRAY ? 1 : type == GL_SAMPLER_BUFFER ? 2 : 0];
    if (t.texture) return t.texture;
    static const uint8_t black[4] = {0, 0, 0, 255};
    if (type == GL_SAMPLER_BUFFER) {
        t.buffer = buffers.add();
        Buffer *b = buffers.get(t.buffer);
        b->storage = take_storage(256);
        memset(b->storage.buffer.contents, 0, 256);
        b->size = 256;
        t.format = MTLPixelFormatR32Float;
        return buffer_texture(t);
    }
    t.target = type == GL_SAMPLER_2D_ARRAY ? GL_TEXTURE_2D_ARRAY : GL_TEXTURE_2D;
    define_level(t, 0, GL_RGBA8, GL_UNSIGNED_BYTE, 1, 1, 1);
    GLuint bound = gl.unpack_buffer;
    gl.unpack_buffer = 0;
    upload(t, 0, 0, 0, 0, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, black);
    gl.unpack_buffer = bound;
    return t.texture;
}

// Opens the pass and sets everything except the index buffer.
static bool prepare_draw() {
    Program *p = programs.get(gl.program);
    if (!p || !p->linked) {
        problem("drawing without a program");
        return false;
    }
    // Creating or filling a texture ends the pass, so collect them first.
    struct Use { id<MTLTexture> texture; id<MTLSamplerState> sampler; };
    Use used[GPU_MAX_UNIFORMS];
    for (int i = 0; i < p->shader.uniform_count; i++) {
        const gpu_uniform &u = p->shader.uniforms[i];
        if (u.texture[GPU_VERTEX] < 0 && u.texture[GPU_FRAGMENT] < 0) continue;
        Texture *t = unit_texture(u.type, p->units[p->locations[i]]);
        id<MTLTexture> texture = !t ? nil : u.type == GL_SAMPLER_BUFFER ? buffer_texture(*t) : realize(*t);
        used[i] = {texture ?: black_texture(u.type), t ? sampler(*t) : plain_sampler(false)};
    }
    Target target = target_of(gl.draw);
    if (!begin_pass(target)) return false;
    const VertexArray &array = vertex_array();
    id<MTLRenderPipelineState> state = pipeline(*p, array, target);
    if (!state || !set_scissor(target.width(), target.height())) return false;
    [pass setRenderPipelineState:state];
    [pass setViewport:MTLViewport{double(gl.viewport[0]), double(gl.viewport[1]), double(gl.viewport[2]), double(gl.viewport[3]), 0, 1}];
    [pass setTriangleFillMode:gl.wireframe ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
    bool stencil = gl.stencil_test && target.stencil;
    // Disabling the depth test also disables depth writes.
    bool depth = gl.depth_test && target.depth;
    [pass setDepthStencilState:depth_stencil({depth ? MTLCompareFunctionLess : MTLCompareFunctionAlways,
        depth && gl.depth_write, stencil, stencil ? compare(gl.stencil_func) : MTLCompareFunctionAlways,
        stencil_operation(gl.stencil_fail), stencil_operation(gl.depth_fail), stencil_operation(gl.stencil_pass),
        gl.stencil_read & 255, gl.stencil_write & 255})];
    [pass setStencilReferenceValue:gl.stencil_ref & 255];

    for (int stage = 0; stage < GPU_STAGES; stage++)
        if (!p->uniforms[stage].empty())
            bind_bytes(stage, p->uniforms[stage].data(), p->uniforms[stage].size(), GPU_UNIFORM_BUFFER);
    for (int i = 0; i < p->shader.uniform_count; i++) {
        const gpu_uniform &u = p->shader.uniforms[i];
        if (u.texture[GPU_VERTEX] >= 0) {
            [pass setVertexTexture:used[i].texture atIndex:u.texture[GPU_VERTEX]];
            [pass setVertexSamplerState:used[i].sampler atIndex:u.texture[GPU_VERTEX]];
        }
        if (u.texture[GPU_FRAGMENT] >= 0) {
            [pass setFragmentTexture:used[i].texture atIndex:u.texture[GPU_FRAGMENT]];
            [pass setFragmentSamplerState:used[i].sampler atIndex:u.texture[GPU_FRAGMENT]];
        }
    }
    for (int i = 0; i < p->shader.attribute_count; i++) {
        const gpu_attribute &a = p->shader.attributes[i];
        for (int slot = a.location; slot < a.location + a.slots; slot++) {
            const Attribute &from = array.attributes[slot];
            if (!from.enabled) {
                static const float value[4] = {0, 0, 0, 1};
                [pass setVertexBytes:value length:sizeof value atIndex:GPU_ATTRIBUTE_BUFFER + slot];
                continue;
            }
            Buffer *b = buffers.get(from.buffer);
            if (!b || !b->storage.buffer) {
                problem("vertex attribute without a buffer");
                return false;
            }
            b->storage.used = serial;
            [pass setVertexBuffer:b->storage.buffer offset:from.offset atIndex:GPU_ATTRIBUTE_BUFFER + slot];
        }
    }
    return true;
}
static bool primitive(GLenum mode, MTLPrimitiveType *type) {
    switch (mode) {
    case GL_TRIANGLES: *type = MTLPrimitiveTypeTriangle; return true;
    case GL_TRIANGLE_STRIP: *type = MTLPrimitiveTypeTriangleStrip; return true;
    case GL_LINES: *type = MTLPrimitiveTypeLine; return true;
    case GL_LINE_STRIP: *type = MTLPrimitiveTypeLineStrip; return true;
    }
    problem("draw mode %#x", mode);
    return false;
}
static void draw_indexed(GLenum mode, int count, GLenum type, const void *indices, int instances, int base_vertex, GLuint base_instance) {
    MTLPrimitiveType kind;
    if (count <= 0 || instances <= 0 || !primitive(mode, &kind)) return;
    Buffer *b = buffers.get(vertex_array().indices);
    if (!b || !b->storage.buffer) return problem("indexed draw without an index buffer");
    if (type != GL_UNSIGNED_SHORT && type != GL_UNSIGNED_INT) return problem("index type %#x", type);
    if (!prepare_draw()) return;
    b->storage.used = serial;
    [pass drawIndexedPrimitives:kind indexCount:count
        indexType:type == GL_UNSIGNED_INT ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
        indexBuffer:b->storage.buffer indexBufferOffset:(uintptr_t)indices
        instanceCount:instances baseVertex:base_vertex baseInstance:base_instance];
}

// ---------------------------------------------------------------------------- OpenGL functions

static void DrawArrays(GLenum mode, GLint first, GLsizei count) {
    MTLPrimitiveType kind;
    if (count > 0 && primitive(mode, &kind) && prepare_draw())
        [pass drawPrimitives:kind vertexStart:first vertexCount:count];
}
static void DrawElementsBaseVertex(GLenum mode, GLsizei count, GLenum type, const void *indices, GLint base) {
    draw_indexed(mode, count, type, indices, 1, base, 0);
}
static void DrawElementsInstancedBaseVertexBaseInstance(GLenum mode, GLsizei count, GLenum type, const void *indices,
                                                        GLsizei instances, GLint base, GLuint base_instance) {
    draw_indexed(mode, count, type, indices, instances, base, base_instance);
}
static void Clear(GLbitfield mask) {
    Target target = target_of(gl.draw);
    if (!target.color || !gl.mask) mask &= ~GL_COLOR_BUFFER_BIT;
    if (!target.depth || !gl.depth_write) mask &= ~GL_DEPTH_BUFFER_BIT;
    if (!target.stencil || !(gl.stencil_write & 255)) mask &= ~GL_STENCIL_BUFFER_BIT;
    if (!mask) return;
    bool whole = !gl.scissor_test && (!(mask & GL_COLOR_BUFFER_BIT) || gl.mask == MTLColorWriteMaskAll)
        && (!(mask & GL_STENCIL_BUFFER_BIT) || (gl.stencil_write & 255) == 255);
    if (whole) {
        begin_pass(target, mask);
        return;
    }
    if (!begin_pass(target) || !set_scissor(target.width(), target.height())) return;
    [pass setViewport:MTLViewport{0, 0, double(target.width()), double(target.height()), 0, 1}];
    [pass setRenderPipelineState:builtin("fill", target, mask & GL_COLOR_BUFFER_BIT ? gl.mask : 0)];
    [pass setDepthStencilState:depth_stencil({MTLCompareFunctionAlways, bool(mask & GL_DEPTH_BUFFER_BIT),
        bool(mask & GL_STENCIL_BUFFER_BIT), MTLCompareFunctionAlways, MTLStencilOperationZero,
        MTLStencilOperationZero, MTLStencilOperationZero, 255, gl.stencil_write & 255})];
    [pass setFragmentBytes:gl.clear length:sizeof gl.clear atIndex:0];
    draw_quad(pass, simd_float4{});
}
struct Rect4 { int x, y, z, w; }; // left, bottom, right, top
static void copy_color(const Target &from, Rect4 s, const Target &to, Rect4 d, bool linear, bool scissor) {
    if (!from.color || !to.color) return problem("copy without a color target");
    if (d.x > d.z) { std::swap(d.x, d.z); std::swap(s.x, s.z); }
    if (d.y > d.w) { std::swap(d.y, d.w); std::swap(s.y, s.w); }
    int w = d.z - d.x, h = d.w - d.y;
    if (!w || !h) return;
    bool same_size = s.z - s.x == w && s.w - s.y == h;
    bool multisampled = from.color.sampleCount > 1;
    if (multisampled && !same_size) return problem("scaled copy from a multisampled target");
    bool inside = s.x >= 0 && s.y >= 0 && s.z <= from.width() && s.w <= from.height()
        && d.x >= 0 && d.y >= 0 && d.z <= to.width() && d.w <= to.height();
    if (same_size && inside && !scissor && from.color != to.color
        && from.color.pixelFormat == to.color.pixelFormat && from.color.sampleCount == to.color.sampleCount) {
        [begin_copy() copyFromTexture:from.color sourceSlice:0 sourceLevel:from.color_level
            sourceOrigin:MTLOriginMake(s.x, s.y, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:to.color
            destinationSlice:0 destinationLevel:to.color_level destinationOrigin:MTLOriginMake(d.x, d.y, 0)];
        return;
    }
    if (from.color == to.color) return problem("copy within one texture");
    if (from.color_level) return problem("scaled copy from a mipmap");
    Target only;
    only.color = to.color;
    only.color_level = to.color_level;
    if (!begin_pass(only)) return;
    bool scissor_test = gl.scissor_test;
    gl.scissor_test = scissor;
    bool visible = set_scissor(only.width(), only.height());
    gl.scissor_test = scissor_test;
    if (!visible) return;
    [pass setViewport:MTLViewport{double(d.x), double(d.y), double(w), double(h), 0, 1}];
    [pass setRenderPipelineState:builtin(multisampled ? "resolve" : "copy", only, MTLColorWriteMaskAll)];
    [pass setFragmentTexture:from.color atIndex:0];
    [pass setFragmentSamplerState:plain_sampler(linear) atIndex:0];
    float fw = from.width(), fh = from.height();
    draw_quad(pass, simd_float4{s.x / fw, s.y / fh, s.z / fw, s.w / fh});
}
static void BlitFramebuffer(GLint sx0, GLint sy0, GLint sx1, GLint sy1, GLint dx0, GLint dy0, GLint dx1, GLint dy1,
                            GLbitfield mask, GLenum filter) {
    Target from = target_of(gl.read), to = target_of(gl.draw);
    if (mask & GL_COLOR_BUFFER_BIT)
        copy_color(from, Rect4{sx0, sy0, sx1, sy1}, to, Rect4{dx0, dy0, dx1, dy1}, filter == GL_LINEAR, gl.scissor_test);
    // OpenGL skips depth and stencil when either side lacks them.
    bool depth = mask & GL_DEPTH_BUFFER_BIT && from.depth && to.depth;
    bool stencil = mask & GL_STENCIL_BUFFER_BIT && from.stencil && to.stencil;
    if (!depth && !stencil) return;
    id<MTLTexture> a = depth ? from.depth : from.stencil, b = depth ? to.depth : to.stencil;
    bool whole = !sx0 && !sy0 && !dx0 && !dy0 && sx1 == int(a.width) && sy1 == int(a.height)
        && dx1 == int(b.width) && dy1 == int(b.height);
    if (!whole || a.width != b.width || a.height != b.height || a.pixelFormat != b.pixelFormat || a.sampleCount != b.sampleCount
        || depth != bool(from.depth) || stencil != bool(from.stencil))
        return problem("partial depth or stencil copy");
    [begin_copy() copyFromTexture:a toTexture:b];
}
static void CopyTexSubImage2D(GLenum, GLint level, GLint x, GLint y, GLint sx, GLint sy, GLsizei w, GLsizei h) {
    Texture *t = textures.get(gl.flat[gl.active]);
    if (!t || !realize(*t)) return problem("copy to a missing texture");
    Target to;
    to.color = t->texture;
    to.color_level = level;
    copy_color(target_of(gl.read), Rect4{sx, sy, sx + w, sy + h}, to, Rect4{x, y, x + w, y + h}, false, false);
}

static void ClearColor(GLfloat r, GLfloat g, GLfloat b, GLfloat a) { gl.clear[0] = r; gl.clear[1] = g; gl.clear[2] = b; gl.clear[3] = a; }
static void ColorMask(GLboolean r, GLboolean g, GLboolean b, GLboolean a) {
    gl.mask = (r ? MTLColorWriteMaskRed : 0) | (g ? MTLColorWriteMaskGreen : 0) | (b ? MTLColorWriteMaskBlue : 0) | (a ? MTLColorWriteMaskAlpha : 0);
}
static void DepthMask(GLboolean on) { gl.depth_write = on; }
static void StencilMask(GLuint mask) { gl.stencil_write = mask; }
static void StencilFunc(GLenum function, GLint ref, GLuint mask) { gl.stencil_func = function; gl.stencil_ref = ref; gl.stencil_read = mask; }
static void StencilOp(GLenum fail, GLenum depth_fail, GLenum pass) { gl.stencil_fail = fail; gl.depth_fail = depth_fail; gl.stencil_pass = pass; }
static void BlendEquationSeparate(GLenum rgb, GLenum alpha) { gl.equation_rgb = rgb; gl.equation_alpha = alpha; }
static void BlendFuncSeparate(GLenum from_rgb, GLenum to_rgb, GLenum from_alpha, GLenum to_alpha) {
    gl.from_rgb = from_rgb; gl.to_rgb = to_rgb; gl.from_alpha = from_alpha; gl.to_alpha = to_alpha;
}
static void BlendFunc(GLenum from, GLenum to) { BlendFuncSeparate(from, to, from, to); }
static void Viewport(GLint x, GLint y, GLsizei w, GLsizei h) { gl.viewport[0] = x; gl.viewport[1] = y; gl.viewport[2] = w; gl.viewport[3] = h; }
static void Scissor(GLint x, GLint y, GLsizei w, GLsizei h) { gl.scissor[0] = x; gl.scissor[1] = y; gl.scissor[2] = w; gl.scissor[3] = h; }
static void PolygonMode(GLenum, GLenum mode) { gl.wireframe = mode == GL_LINE; }
static void LineWidth(GLfloat) {} // Metal lines are one pixel wide.
static void PointSize(GLfloat) {}
static void set_capability(GLenum capability, bool on) {
    switch (capability) {
    case GL_BLEND: gl.blend = on; return;
    case GL_DEPTH_TEST: gl.depth_test = on; return;
    case GL_STENCIL_TEST: gl.stencil_test = on; return;
    case GL_SCISSOR_TEST: gl.scissor_test = on; return;
    case GL_CULL_FACE: case GL_FRAMEBUFFER_SRGB:
        if (on) problem("enabling %#x", capability);
        return;
    // Metal always behaves as if these were on, or they do nothing here.
    case GL_MULTISAMPLE: case GL_PROGRAM_POINT_SIZE: case GL_TEXTURE_2D: case GL_LINE_SMOOTH: case GL_POLYGON_SMOOTH:
    case GL_POINT_SMOOTH: case GL_DITHER: case GL_DEBUG_OUTPUT: case GL_DEBUG_OUTPUT_SYNCHRONOUS: return;
    }
    problem("capability %#x", capability);
}
static void Enable(GLenum capability) { set_capability(capability, true); }
static void Disable(GLenum capability) { set_capability(capability, false); }

template <class T, Table<T> &table> static void generate(GLsizei count, GLuint *names) {
    for (int i = 0; i < count; i++) names[i] = table.add();
}
static void forget(GLuint &binding, GLuint name) { if (binding == name) binding = 0; }
template <class T, Table<T> &table> static void remove_all(GLsizei count, const GLuint *names) {
    for (int i = 0; i < count; i++) {
        GLuint name = names[i];
        if (!name) continue;
        if constexpr (std::is_same_v<T, Texture>)
            for (int unit = 0; unit < UNITS; unit++) { forget(gl.flat[unit], name); forget(gl.layered[unit], name); forget(gl.buffered[unit], name); }
        if constexpr (std::is_same_v<T, Buffer>) { forget(gl.array_buffer, name); forget(gl.unpack_buffer, name); forget(gl.texture_buffer, name); forget(vertex_array().indices, name); }
        if constexpr (std::is_same_v<T, Framebuffer>) { forget(gl.draw, name); forget(gl.read, name); }
        if constexpr (std::is_same_v<T, Renderbuffer>) forget(gl.renderbuffer, name);
        if constexpr (std::is_same_v<T, VertexArray>) forget(gl.vertex_array, name);
        table.remove(name);
    }
}

static GLuint *buffer_binding(GLenum target) {
    switch (target) {
    case GL_ARRAY_BUFFER: return &gl.array_buffer;
    case GL_ELEMENT_ARRAY_BUFFER: return &vertex_array().indices;
    case GL_PIXEL_UNPACK_BUFFER: return &gl.unpack_buffer;
    case GL_TEXTURE_BUFFER: return &gl.texture_buffer;
    }
    problem("buffer target %#x", target);
    return nullptr;
}
static void BindBuffer(GLenum target, GLuint name) { if (GLuint *binding = buffer_binding(target)) *binding = name; }
static void BufferData(GLenum target, GLsizeiptr size, const void *data, GLenum) {
    GLuint *binding = buffer_binding(target);
    Buffer *b = binding ? buffers.get(*binding) : nullptr;
    if (!b) return problem("filling a missing buffer");
    if (!b->storage.buffer || size > GLsizeiptr(b->storage.buffer.length) || in_use(b->storage.used)) {
        retire(b->storage);
        b->storage = take_storage(size);
    }
    b->size = size;
    if (data) memcpy(b->storage.buffer.contents, data, size);
}
static void BufferSubData(GLenum target, GLintptr offset, GLsizeiptr size, const void *data) {
    GLuint *binding = buffer_binding(target);
    Buffer *b = binding ? buffers.get(*binding) : nullptr;
    if (!b || offset < 0 || size < 0 || size_t(offset + size) > b->size) return problem("write outside a buffer");
    if (in_use(b->storage.used)) {
        Storage next = take_storage(b->size);
        memcpy(next.buffer.contents, b->storage.buffer.contents, b->size);
        retire(b->storage);
        b->storage = next;
    }
    memcpy((uint8_t *)b->storage.buffer.contents + offset, data, size);
}

static void BindVertexArray(GLuint name) { gl.vertex_array = name; }
static void EnableVertexAttribArray(GLuint index) { if (index < GPU_MAX_ATTRIBUTES) vertex_array().attributes[index].enabled = true; }
static void VertexAttribDivisor(GLuint index, GLuint divisor) { if (index < GPU_MAX_ATTRIBUTES) vertex_array().attributes[index].divisor = divisor; }
static void VertexAttribPointer(GLuint index, GLint size, GLenum type, GLboolean normalized, GLsizei stride, const void *pointer) {
    if (index >= GPU_MAX_ATTRIBUTES || size < 1 || size > 4) return problem("vertex attribute %u with %d components", index, size);
    static const MTLVertexFormat floats[] = {MTLVertexFormatFloat, MTLVertexFormatFloat2, MTLVertexFormatFloat3, MTLVertexFormatFloat4};
    static const MTLVertexFormat bytes[] = {MTLVertexFormatUChar, MTLVertexFormatUChar2, MTLVertexFormatUChar3, MTLVertexFormatUChar4};
    static const MTLVertexFormat unorms[] = {MTLVertexFormatUCharNormalized, MTLVertexFormatUChar2Normalized, MTLVertexFormatUChar3Normalized, MTLVertexFormatUChar4Normalized};
    static const MTLVertexFormat halves[] = {MTLVertexFormatHalf, MTLVertexFormatHalf2, MTLVertexFormatHalf3, MTLVertexFormatHalf4};
    Attribute &a = vertex_array().attributes[index];
    int bytes_each = 4;
    switch (type) {
    case GL_FLOAT: a.format = floats[size - 1]; break;
    case GL_UNSIGNED_BYTE: a.format = (normalized ? unorms : bytes)[size - 1]; bytes_each = 1; break;
    case GL_HALF_FLOAT: a.format = halves[size - 1]; bytes_each = 2; break;
    default: return problem("vertex attribute type %#x", type);
    }
    a.stride = stride ? stride : size * bytes_each;
    a.offset = (uintptr_t)pointer;
    a.buffer = gl.array_buffer;
    if (a.stride % 4 || a.offset % 4) problem("unaligned vertex attribute");
}

static GLuint *texture_binding(GLenum target) {
    switch (target) {
    case GL_TEXTURE_2D: return &gl.flat[gl.active];
    case GL_TEXTURE_2D_ARRAY: return &gl.layered[gl.active];
    case GL_TEXTURE_BUFFER: return &gl.buffered[gl.active];
    }
    problem("texture target %#x", target);
    return nullptr;
}
static Texture *bound_texture(GLenum target) {
    GLuint *binding = texture_binding(target);
    Texture *t = binding ? find_texture(target, *binding) : nullptr;
    if (binding && !t) problem("texture %u does not exist", *binding);
    return t;
}
static void ActiveTexture(GLenum unit) {
    if (unit - GL_TEXTURE0 < UNITS) gl.active = unit - GL_TEXTURE0;
    else problem("texture unit %u", unit - GL_TEXTURE0);
}
static void BindTexture(GLenum target, GLuint name) {
    GLuint *binding = texture_binding(target);
    if (!binding) return;
    *binding = name;
    if (Texture *t = textures.get(name)) if (!t->target) t->target = target;
}
static void PixelStorei(GLenum name, GLint value) {
    if (name == GL_UNPACK_ALIGNMENT) gl.unpack_alignment = value;
    else if (name == GL_UNPACK_ROW_LENGTH) gl.unpack_row = value;
    else if (name != GL_PACK_ALIGNMENT) problem("pixel store %#x", name);
}
static void TexParameteri(GLenum target, GLenum name, GLint value) {
    Texture *t = bound_texture(target);
    if (!t) return;
    t->sampler = nil;
    switch (name) {
    case GL_TEXTURE_MIN_FILTER: t->min = value; return;
    case GL_TEXTURE_MAG_FILTER: t->mag = value; return;
    case GL_TEXTURE_WRAP_S: t->wrap_s = value; return;
    case GL_TEXTURE_WRAP_T: t->wrap_t = value; return;
    case GL_TEXTURE_WRAP_R: return;
    case GL_TEXTURE_MAX_LEVEL: t->max_level = value; return;
    case GL_TEXTURE_BASE_LEVEL: if (value) problem("texture base level %d", value); return;
    }
    problem("texture parameter %#x = %#x", name, value);
}
static bool has_data(const void *data) { return data || gl.unpack_buffer; }
static void TexImage2D(GLenum target, GLint level, GLint internal, GLsizei w, GLsizei h, GLint, GLenum format, GLenum type, const void *data) {
    Texture *t = bound_texture(target);
    if (!t) return;
    define_level(*t, level, internal, type, w, h, 1);
    if (has_data(data)) upload(*t, level, 0, 0, 0, w, h, 1, format, type, data);
}
static void TexImage3D(GLenum target, GLint level, GLint internal, GLsizei w, GLsizei h, GLsizei d, GLint, GLenum format, GLenum type, const void *data) {
    Texture *t = bound_texture(target);
    if (!t) return;
    define_level(*t, level, internal, type, w, h, d);
    if (has_data(data)) upload(*t, level, 0, 0, 0, w, h, d, format, type, data);
}
static void TexSubImage3D(GLenum target, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, GLsizei d, GLenum format, GLenum type, const void *data) {
    if (Texture *t = bound_texture(target)) upload(*t, level, x, y, z, w, h, d, format, type, data);
}
static void CompressedTexSubImage3D(GLenum target, GLint level, GLint x, GLint y, GLint z, GLsizei w, GLsizei h, GLsizei d, GLenum format, GLsizei, const void *data) {
    Texture *t = bound_texture(target);
    if (!t) return;
    if (pixel_format(format, 0) != t->format) return problem("compressed upload in another format");
    upload(*t, level, x, y, z, w, h, d, format, 0, data);
}
static void GenerateMipmap(GLenum target) {
    Texture *t = bound_texture(target);
    if (!t) return;
    Level level = t->levels[0];
    for (int i = 1; i < 15 && (level.width > 1 || level.height > 1); i++) {
        level.width = MAX(level.width / 2, 1);
        level.height = MAX(level.height / 2, 1);
        t->levels[i] = level;
    }
    id<MTLTexture> texture = realize(*t);
    if (texture.mipmapLevelCount > 1) [begin_copy() generateMipmapsForTexture:texture];
}
static void TexBuffer(GLenum target, GLenum internal, GLuint buffer) {
    Texture *t = bound_texture(target);
    if (!t) return;
    t->format = pixel_format(internal, 0);
    t->buffer = buffer;
    t->texture = nil;
}

static void BindRenderbuffer(GLenum, GLuint name) { gl.renderbuffer = name; }
static void RenderbufferStorageMultisample(GLenum, GLsizei samples, GLenum internal, GLsizei w, GLsizei h) {
    Renderbuffer *r = renderbuffers.get(gl.renderbuffer);
    if (!r) return problem("no renderbuffer bound");
    MTLPixelFormat format = pixel_format(internal, 0);
    if (format == MTLPixelFormatInvalid || w <= 0 || h <= 0) return;
    int count = samples > 2 ? 4 : samples > 1 ? 2 : 1;
    @autoreleasepool {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
        d.textureType = count > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
        d.sampleCount = count;
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        r->texture = [device newTextureWithDescriptor:d];
        if (!r->texture) problem("cannot create a %dx%d target", w, h);
    }
}
static void RenderbufferStorage(GLenum target, GLenum internal, GLsizei w, GLsizei h) { RenderbufferStorageMultisample(target, 0, internal, w, h); }
static void BindFramebuffer(GLenum target, GLuint name) {
    if (target != GL_READ_FRAMEBUFFER) gl.draw = name;
    if (target != GL_DRAW_FRAMEBUFFER) gl.read = name;
}
static void attach(GLenum target, GLenum point, Attachment attachment) {
    Framebuffer *f = framebuffers.get(target == GL_READ_FRAMEBUFFER ? gl.read : gl.draw);
    if (!f) return problem("attaching to the window");
    switch (point) {
    case GL_COLOR_ATTACHMENT0: f->color = attachment; return;
    case GL_DEPTH_ATTACHMENT: f->depth = attachment; return;
    case GL_STENCIL_ATTACHMENT: f->stencil = attachment; return;
    case GL_DEPTH_STENCIL_ATTACHMENT: f->depth = f->stencil = attachment; return;
    }
    problem("attachment %#x", point);
}
static void FramebufferTexture2D(GLenum target, GLenum point, GLenum, GLuint name, GLint level) { attach(target, point, {name, false, level}); }
static void FramebufferRenderbuffer(GLenum target, GLenum point, GLenum, GLuint name) { attach(target, point, {name, true, 0}); }

// ---------------------------------------------------------------------------- programs

static GLuint CreateShader(GLenum type) {
    GLuint name = shaders.add();
    shaders.get(name)->type = type;
    return name;
}
static void ShaderSource(GLuint name, GLsizei count, const GLchar *const *strings, const GLint *lengths) {
    Shader *s = shaders.get(name);
    if (!s) return;
    s->source.clear();
    for (int i = 0; i < count; i++)
        s->source += lengths && lengths[i] >= 0 ? std::string(strings[i], lengths[i]) : std::string(strings[i]);
}
static void CompileShader(GLuint) {} // Metal needs both stages, so LinkProgram does the work.
static void copy_log(const std::string &log, GLsizei size, GLsizei *length, GLchar *out) {
    int count = size > 0 ? MIN(int(log.size()), size - 1) : 0;
    if (size > 0) { memcpy(out, log.data(), count); out[count] = 0; }
    if (length) *length = count;
}
static void GetShaderiv(GLuint name, GLenum what, GLint *value) {
    Shader *s = shaders.get(name);
    switch (what) {
    case GL_COMPILE_STATUS: *value = s != nullptr; return;
    case GL_INFO_LOG_LENGTH: *value = 0; return;
    case GL_SHADER_TYPE: *value = s ? s->type : 0; return;
    }
    problem("shader query %#x", what);
}
static void GetShaderInfoLog(GLuint, GLsizei size, GLsizei *length, GLchar *log) { copy_log("", size, length, log); }
static void DeleteShader(GLuint name) { shaders.remove(name); }

static GLuint CreateProgram() { return programs.add(); }
static void AttachShader(GLuint program, GLuint name) {
    Program *p = programs.get(program);
    Shader *s = shaders.get(name);
    if (!p || !s) return;
    if (s->type == GL_VERTEX_SHADER) p->shaders[GPU_VERTEX] = name;
    else if (s->type == GL_FRAGMENT_SHADER) p->shaders[GPU_FRAGMENT] = name;
    else problem("shader type %#x", s->type);
}
static void DetachShader(GLuint program, GLuint name) {
    if (Program *p = programs.get(program)) for (GLuint &shader : p->shaders) forget(shader, name);
}
static void BindAttribLocation(GLuint program, GLuint index, const GLchar *name) {
    Program *p = programs.get(program);
    if (!p) return;
    gpu_attribute wanted = {};
    snprintf(wanted.name, sizeof wanted.name, "%s", name);
    wanted.location = index;
    p->wanted.push_back(wanted);
}
static bool link(Program &p) {
    Shader *vertex = shaders.get(p.shaders[GPU_VERTEX]), *fragment = shaders.get(p.shaders[GPU_FRAGMENT]);
    if (!vertex || !fragment) { p.log = "a stage is missing"; return false; }
    if (!gpu_shader_translate(vertex->source.c_str(), fragment->source.c_str(), p.wanted.data(), int(p.wanted.size()), &p.shader)) {
        p.log = p.shader.log;
        return false;
    }
    @autoreleasepool {
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion2_3;
        // The game's shaders divide by zero and expect the result to be clamped, which fast math does not
        // promise. Safe math does, but makes the game's blurs up to 5 times slower.
        if (@available(macOS 15, *)) options.mathMode = MTLMathModeRelaxed;
        for (int i = 0; i < GPU_FUNCTIONS; i++) {
            p.functions[i] = nil;
            if (!p.shader.msl[i]) continue;
            NSError *error;
            id<MTLLibrary> library = [device newLibraryWithSource:@(p.shader.msl[i]) options:options error:&error];
            p.functions[i] = [library newFunctionWithName:@"main0"];
            if (!p.functions[i]) p.log = std::string(error.description.UTF8String) + "\n" + p.shader.msl[i];
        }
    }
    gpu_shader_free(&p.shader);
    if (!p.log.empty()) return false;
    int location = 0;
    p.locations.clear();
    for (int i = 0; i < p.shader.uniform_count; i++) {
        p.locations.push_back(location);
        location += p.shader.uniforms[i].count;
    }
    p.units.assign(location, 0);
    for (int stage = 0; stage < GPU_STAGES; stage++) p.uniforms[stage].assign(p.shader.uniform_size[stage], 0);
    return true;
}
static void LinkProgram(GLuint name) {
    Program *p = programs.get(name);
    if (!p) return;
    p->log.clear();
    p->pipelines.clear();
    p->linked = link(*p);
    if (!p->linked) problem("shader: %s", p->log.c_str());
}
static void GetProgramiv(GLuint name, GLenum what, GLint *value) {
    Program *p = programs.get(name);
    if (!p) { *value = 0; return; }
    switch (what) {
    case GL_LINK_STATUS: case GL_VALIDATE_STATUS: *value = p->linked; return;
    case GL_INFO_LOG_LENGTH: *value = p->log.empty() ? 0 : int(p->log.size()) + 1; return;
    case GL_ACTIVE_UNIFORMS: *value = p->shader.uniform_count; return;
    case GL_ACTIVE_UNIFORM_MAX_LENGTH: *value = sizeof(gpu_uniform::name) + 3; return;
    case GL_ACTIVE_ATTRIBUTES: *value = p->shader.attribute_count; return;
    }
    problem("program query %#x", what);
}
static void GetProgramInfoLog(GLuint name, GLsizei size, GLsizei *length, GLchar *log) {
    Program *p = programs.get(name);
    copy_log(p ? p->log : "", size, length, log);
}
static void GetActiveUniform(GLuint name, GLuint index, GLsizei size, GLsizei *length, GLint *count, GLenum *type, GLchar *out) {
    Program *p = programs.get(name);
    if (!p || int(index) >= p->shader.uniform_count) return problem("uniform index %u", index);
    const gpu_uniform &u = p->shader.uniforms[index];
    *count = u.count;
    *type = u.type;
    copy_log(std::string(u.name) + (u.count > 1 ? "[0]" : ""), size, length, out);
}
static GLint GetUniformLocation(GLuint name, const GLchar *wanted) {
    Program *p = programs.get(name);
    if (!p) return -1;
    std::string base = wanted;
    int element = 0;
    size_t bracket = base.find('[');
    if (bracket != std::string::npos) {
        element = atoi(base.c_str() + bracket + 1);
        base.resize(bracket);
    }
    for (int i = 0; i < p->shader.uniform_count; i++)
        if (base == p->shader.uniforms[i].name)
            return element < p->shader.uniforms[i].count ? p->locations[i] + element : -1;
    return -1;
}
static void UseProgram(GLuint name) { gl.program = name; }
static void DeleteProgram(GLuint name) {
    forget(gl.program, name);
    programs.remove(name);
}
static void set_uniform(GLint location, GLsizei count, int columns, int rows, const void *data) {
    Program *p = programs.get(gl.program);
    if (!p || location < 0) return;
    for (int i = p->shader.uniform_count - 1; i >= 0; i--) {
        const gpu_uniform &u = p->shader.uniforms[i];
        int element = location - p->locations[i];
        if (element < 0) continue;
        count = MIN(count, u.count - element);
        if (u.texture[GPU_VERTEX] >= 0 || u.texture[GPU_FRAGMENT] >= 0) {
            for (int e = 0; e < count; e++) p->units[location + e] = ((const GLint *)data)[e];
            return;
        }
        if (u.columns != columns || u.rows != rows) return problem("uniform %s set with %dx%d values", u.name, columns, rows);
        // Array elements and matrix columns start at multiples of 16 bytes.
        for (int stage = 0; stage < GPU_STAGES; stage++) {
            if (u.offset[stage] < 0) continue;
            uint8_t *to = p->uniforms[stage].data() + u.offset[stage] + element * columns * 16;
            for (int c = 0; c < count * columns; c++) memcpy(to + 16 * c, (const uint8_t *)data + 4 * rows * c, 4 * rows);
        }
        return;
    }
}
template <class T, int size> static void UniformVector(GLint location, GLsizei count, const T *data) { set_uniform(location, count, 1, size, data); }
template <int columns> static void UniformMatrix(GLint location, GLsizei count, GLboolean transpose, const GLfloat *data) {
    if (transpose) problem("transposed uniform");
    set_uniform(location, count, columns, 4, data);
}

// ---------------------------------------------------------------------------- queries

static const char *const extensions[] = {"GL_EXT_texture_compression_s3tc"};
static const GLubyte *GetString(GLenum name) {
    static std::string renderer;
    switch (name) {
    case GL_VENDOR: return (const GLubyte *)"Apple";
    case GL_RENDERER: renderer = std::string(device.name.UTF8String) + " (Metal)"; return (const GLubyte *)renderer.c_str();
    case GL_VERSION: return (const GLubyte *)"3.3.0 Metal";
    case GL_SHADING_LANGUAGE_VERSION: return (const GLubyte *)"3.30";
    case GL_EXTENSIONS: return (const GLubyte *)extensions[0];
    }
    problem("string query %#x", name);
    return (const GLubyte *)"";
}
static const GLubyte *GetStringi(GLenum name, GLuint index) {
    return name == GL_EXTENSIONS && index < SDL_arraysize(extensions) ? (const GLubyte *)extensions[index] : nullptr;
}
static void GetIntegerv(GLenum name, GLint *value) {
    switch (name) {
    case GL_NUM_EXTENSIONS: *value = SDL_arraysize(extensions); return;
    case GL_MAJOR_VERSION: case GL_MINOR_VERSION: *value = 3; return;
    case GL_MAX_TEXTURE_SIZE: case GL_MAX_RENDERBUFFER_SIZE: *value = 16384; return;
    case GL_MAX_ARRAY_TEXTURE_LAYERS: case GL_MAX_3D_TEXTURE_SIZE: *value = 2048; return;
    case GL_MAX_SAMPLES: *value = 4; return;
    case GL_SAMPLES: *value = 0; return;
    case GL_MAX_TEXTURE_IMAGE_UNITS: *value = 16; return;
    case GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS: *value = UNITS; return;
    case GL_MAX_VERTEX_ATTRIBS: *value = GPU_MAX_ATTRIBUTES; return;
    case GL_FRAMEBUFFER_BINDING: *value = gl.draw; return;
    case GL_READ_FRAMEBUFFER_BINDING: *value = gl.read; return;
    case GL_VIEWPORT: memcpy(value, gl.viewport, sizeof gl.viewport); return;
    }
    problem("integer query %#x", name);
    *value = 0;
}
static GLenum GetError() { return GL_NO_ERROR; }

// ---------------------------------------------------------------------------- entry points

void *gpu_proc(const char *name) {
#define F(function) {"gl" #function, (void *)function}
#define G(name, function) {"gl" name, (void *)function}
    static const std::unordered_map<std::string, void *> functions = {
        F(ActiveTexture), F(AttachShader), F(BindAttribLocation), F(BindBuffer), F(BindFramebuffer), F(BindRenderbuffer),
        F(BindTexture), F(BindVertexArray), F(BlendEquationSeparate), F(BlendFunc), F(BlendFuncSeparate), F(BlitFramebuffer),
        F(BufferData), F(BufferSubData), F(Clear), F(ClearColor), F(ColorMask), F(CompileShader), F(CompressedTexSubImage3D),
        F(CopyTexSubImage2D), F(CreateProgram), F(CreateShader), F(DeleteProgram), F(DeleteShader), F(DepthMask),
        F(DetachShader), F(Disable), F(DrawArrays), F(DrawElementsBaseVertex), F(DrawElementsInstancedBaseVertexBaseInstance),
        F(Enable), F(EnableVertexAttribArray), F(FramebufferRenderbuffer), F(FramebufferTexture2D), F(GenerateMipmap),
        F(GetActiveUniform), F(GetError), F(GetIntegerv), F(GetProgramInfoLog), F(GetProgramiv), F(GetShaderInfoLog),
        F(GetShaderiv), F(GetString), F(GetStringi), F(GetUniformLocation), F(LineWidth), F(LinkProgram), F(PixelStorei),
        F(PointSize), F(PolygonMode), F(RenderbufferStorage), F(RenderbufferStorageMultisample), F(Scissor), F(ShaderSource),
        F(StencilFunc), F(StencilMask), F(StencilOp), F(TexBuffer), F(TexImage2D), F(TexImage3D), F(TexParameteri),
        F(TexSubImage3D), F(UseProgram), F(VertexAttribDivisor), F(VertexAttribPointer), F(Viewport),
        G("GenBuffers", (generate<Buffer, buffers>)), G("DeleteBuffers", (remove_all<Buffer, buffers>)),
        G("GenTextures", (generate<Texture, textures>)), G("DeleteTextures", (remove_all<Texture, textures>)),
        G("GenRenderbuffers", (generate<Renderbuffer, renderbuffers>)), G("DeleteRenderbuffers", (remove_all<Renderbuffer, renderbuffers>)),
        G("GenFramebuffers", (generate<Framebuffer, framebuffers>)), G("DeleteFramebuffers", (remove_all<Framebuffer, framebuffers>)),
        G("GenVertexArrays", (generate<VertexArray, vertex_arrays>)), G("DeleteVertexArrays", (remove_all<VertexArray, vertex_arrays>)),
        G("Uniform1fv", (UniformVector<GLfloat, 1>)), G("Uniform2fv", (UniformVector<GLfloat, 2>)),
        G("Uniform3fv", (UniformVector<GLfloat, 3>)), G("Uniform4fv", (UniformVector<GLfloat, 4>)),
        G("Uniform1iv", (UniformVector<GLint, 1>)), G("Uniform2iv", (UniformVector<GLint, 2>)),
        G("Uniform3iv", (UniformVector<GLint, 3>)), G("Uniform4iv", (UniformVector<GLint, 4>)),
        G("Uniform1uiv", (UniformVector<GLuint, 1>)), G("Uniform2uiv", (UniformVector<GLuint, 2>)),
        G("Uniform3uiv", (UniformVector<GLuint, 3>)), G("Uniform4uiv", (UniformVector<GLuint, 4>)),
        G("UniformMatrix4fv", UniformMatrix<4>), G("UniformMatrix2x4fv", UniformMatrix<2>),
    };
#undef F
#undef G
    auto found = functions.find(name);
    return found == functions.end() ? nullptr : found->second;
}

// ---------------------------------------------------------------------------- window

static void resize() {
    int w = 0, h = 0;
    if (!window || !SDL_GetWindowSizeInPixels(window, &w, &h) || w <= 0 || h <= 0) return;
    if (int(screen.width) == w && int(screen.height) == h) return;
    @autoreleasepool {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        screen = [device newTextureWithDescriptor:d];
        layer.drawableSize = CGSizeMake(w, h);
    }
}
bool gpu_attach(SDL_Window *next) {
    if (next == window) return true;
    if (view) {
        submit();
        SDL_Metal_DestroyView(view);
        view = nullptr;
        layer = nil;
        screen = nil;
    }
    window = next;
    if (!window) return true;
    @autoreleasepool {
        if (!device) {
            device = MTLCreateSystemDefaultDevice();
            queue = [device newCommandQueue];
        }
        view = SDL_Metal_CreateView(window);
        if (!device || !view) {
            w64_log("[gpu] cannot attach Metal: %s", SDL_GetError());
            window = nullptr;
            return false;
        }
        layer = (__bridge CAMetalLayer *)SDL_Metal_GetLayer(view);
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;
        layer.displaySyncEnabled = vsync;
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        layer.colorspace = srgb;
        CGColorSpaceRelease(srgb);
    }
    resize();
    gl.viewport[2] = gl.scissor[2] = int(screen.width);
    gl.viewport[3] = gl.scissor[3] = int(screen.height);
    w64_log("[gpu] Metal on %s, %dx%d", device.name.UTF8String, int(screen.width), int(screen.height));
    return true;
}
void gpu_set_vsync(bool on) {
    vsync = on;
    layer.displaySyncEnabled = on;
}
void gpu_present(void) {
    if (!window) return;
    submit();
    @autoreleasepool {
        NSWindow *native = (__bridge NSWindow *)SDL_GetPointerProperty(SDL_GetWindowProperties(window),
            SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, nullptr);
        // A hidden window gets no drawables, so keep time without one.
        bool visible = native.occlusionState & NSWindowOcclusionStateVisible;
        id<CAMetalDrawable> drawable = visible ? [layer nextDrawable] : nil;
        if (drawable) {
            Target target;
            target.color = drawable.texture;
            MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
            d.colorAttachments[0].texture = target.color;
            d.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            d.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> encoder = [record() renderCommandEncoderWithDescriptor:d];
            [encoder setRenderPipelineState:builtin("copy", target, MTLColorWriteMaskAll)];
            [encoder setFragmentTexture:screen atIndex:0];
            [encoder setFragmentSamplerState:plain_sampler(true) atIndex:0];
            draw_quad(encoder, simd_float4{0, 1, 1, 0});
            [encoder endEncoding];
            [record() presentDrawable:drawable];
            submit();
        } else if (vsync) SDL_Delay(15);
    }
    frame++;
    trim_pool();
    resize();
}
uint8_t *gpu_read_frame(int *width, int *height) {
    if (!screen) return nullptr;
    size_t w = screen.width, h = screen.height;
    uint8_t *pixels = (uint8_t *)malloc(w * h * 4);
    @autoreleasepool {
        id<MTLBuffer> buffer = [device newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
        [begin_copy() copyFromTexture:screen sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(w, h, 1) toBuffer:buffer destinationOffset:0 destinationBytesPerRow:w * 4
            destinationBytesPerImage:w * h * 4];
        [submit() waitUntilCompleted];
        memcpy(pixels, buffer.contents, w * h * 4);
    }
    *width = int(w);
    *height = int(h);
    return pixels;
}
