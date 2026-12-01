#include "video/VideoEngine.hpp"
#include "video/GlLoader.hpp"

#ifndef GL_UNPACK_ROW_LENGTH
#define GL_UNPACK_ROW_LENGTH 0x0CF2
#endif
#ifndef GL_UNPACK_SKIP_ROWS
#define GL_UNPACK_SKIP_ROWS 0x0CF3
#endif
#ifndef GL_UNPACK_SKIP_PIXELS
#define GL_UNPACK_SKIP_PIXELS 0x0CF4
#endif

#if defined(_MSC_VER)
#pragma warning(push, 0)
#elif defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wmissing-field-initializers"
#pragma GCC diagnostic ignored "-Wunused-but-set-variable"
#endif
#define STB_IMAGE_IMPLEMENTATION
#include <stb_image.h>
#if defined(_MSC_VER)
#pragma warning(pop)
#elif defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic pop
#endif

#include <algorithm>
#include <array>
#include <vector>

namespace video {

namespace {

constexpr const char* kVertexShaderSrc = R"GLSL(
#version 330 core
layout (location = 0) in vec2 aPos;
layout (location = 1) in vec2 aTexCoord;

out vec2 vTexCoord;

void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
    vTexCoord = aTexCoord;
}
)GLSL";

constexpr const char* kFragmentShaderSrc = R"GLSL(
#version 330 core
in vec2 vTexCoord;
out vec4 FragColor;

uniform sampler2D uTexture;
uniform float uZoom;
uniform vec2 uPivot;
uniform vec2 uTexelSize;
uniform float uSharpen;

void main() {
    float safeZoom = max(uZoom, 1.0);
    float span = 1.0 / safeZoom;
    vec2 halfSpan = vec2(span * 0.5);

    // Contraint le centre effectif afin de ne jamais sortir de [0, 1]^2
    vec2 clampedCenter = clamp(uPivot, halfSpan, vec2(1.0) - halfSpan);
    vec2 uvMin = clampedCenter - halfSpan;
    vec2 uv = uvMin + vTexCoord * span;

    vec3 col = texture(uTexture, uv).rgb;

    // Leger filtre de nettete adaptatif lorsque le zoom numerique est actif
    float strength = clamp(uSharpen * (safeZoom - 1.0) / 3.0, 0.0, 0.45);
    if (strength > 0.001) {
        vec3 n = texture(uTexture, uv + vec2(0.0, -uTexelSize.y)).rgb;
        vec3 s = texture(uTexture, uv + vec2(0.0,  uTexelSize.y)).rgb;
        vec3 e = texture(uTexture, uv + vec2( uTexelSize.x, 0.0)).rgb;
        vec3 w = texture(uTexture, uv + vec2(-uTexelSize.x, 0.0)).rgb;
        vec3 blur = (n + s + e + w) * 0.25;
        col = clamp(col + (col - blur) * (strength * 2.0), 0.0, 1.0);
    }

    FragColor = vec4(col, 1.0);
}
)GLSL";

} // namespace

struct VideoEngine::Impl {
    gl33::Functions gl;
};

VideoEngine::VideoEngine() : impl_(std::make_unique<Impl>()) {}

VideoEngine::~VideoEngine() {
    shutdown();
}

bool VideoEngine::initialize() {
    if (initialized_) {
        return true;
    }
    if (!impl_->gl.load()) {
        lastError_ = "Impossible de charger les fonctions OpenGL 3.3 Core.";
        return false;
    }

    if (!createShaderProgram() || !createQuadGeometry()) {
        shutdown();
        return false;
    }

    GLint glMaxTex = 4096;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &glMaxTex);
    if (glMaxTex > 0) {
        maxTextureDimension_ = std::min<uint32_t>(8192u, static_cast<uint32_t>(glMaxTex));
    }

    glGenTextures(1, &inputTexture_);
    glBindTexture(GL_TEXTURE_2D, inputTexture_);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, static_cast<GLint>(gl33::kClampToEdge));
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, static_cast<GLint>(gl33::kClampToEdge));

    // Image de demarrage 16:9 neutre en attendant la premiere trame camera/simulation
    std::vector<uint8_t> blank(16u * 9u * 4u, 22);
    for (size_t i = 3; i < blank.size(); i += 4) {
        blank[i] = 255;
    }
    if (!uploadRgbaPixels(blank.data(), 16, 9)) {
        shutdown();
        return false;
    }

    // FBO verrouille a 1280x720 par defaut (ou 1920x1080 si configure avant initialize)
    if (!ensureFramebufferSize(outputWidth_, outputHeight_)) {
        shutdown();
        return false;
    }

    initialized_ = true;
    return true;
}

bool VideoEngine::setOutputPreset(OutputResolution preset) {
    if (preset == OutputResolution::FullHD1080) {
        return setOutputResolution(1920, 1080);
    }
    return setOutputResolution(1280, 720);
}

bool VideoEngine::setOutputResolution(uint32_t width, uint32_t height) {
    if (width != 1280u && width != 1920u) {
        width = std::clamp(width, 64u, std::min(1920u, maxTextureDimension_));
    }
    if (height != 720u && height != 1080u) {
        height = std::clamp(height, 64u, std::min(1080u, maxTextureDimension_));
    }
    if (!initialized_) {
        outputWidth_ = width;
        outputHeight_ = height;
        return true;
    }
    return ensureFramebufferSize(width, height);
}

void VideoEngine::shutdown() {
    if (impl_ && shaderProgram_ != 0 && impl_->gl.DeleteProgram) {
        impl_->gl.DeleteProgram(shaderProgram_);
    }
    shaderProgram_ = 0;

    if (impl_ && vbo_ != 0 && impl_->gl.DeleteBuffers) {
        impl_->gl.DeleteBuffers(1, &vbo_);
    }
    vbo_ = 0;

    if (impl_ && vao_ != 0 && impl_->gl.DeleteVertexArrays) {
        impl_->gl.DeleteVertexArrays(1, &vao_);
    }
    vao_ = 0;

    if (impl_ && fbo_ != 0 && impl_->gl.DeleteFramebuffers) {
        impl_->gl.DeleteFramebuffers(1, &fbo_);
    }
    fbo_ = 0;

    if (inputTexture_ != 0) {
        glDeleteTextures(1, &inputTexture_);
        inputTexture_ = 0;
    }
    if (outputTexture_ != 0) {
        glDeleteTextures(1, &outputTexture_);
        outputTexture_ = 0;
    }

    initialized_ = false;
}

bool VideoEngine::createShaderProgram() {
    auto compile = [this](GLenum type, const char* src, GLuint& outShader) -> bool {
        outShader = impl_->gl.CreateShader(type);
        impl_->gl.ShaderSource(outShader, 1, &src, nullptr);
        impl_->gl.CompileShader(outShader);

        GLint status = 0;
        impl_->gl.GetShaderiv(outShader, gl33::kCompileStatus, &status);
        if (status == GL_FALSE) {
            char logBuf[1024]{};
            impl_->gl.GetShaderInfoLog(outShader, sizeof(logBuf), nullptr, logBuf);
            lastError_ = std::string("Erreur compilation shader GLSL: ") + logBuf;
            impl_->gl.DeleteShader(outShader);
            outShader = 0;
            return false;
        }
        return true;
    };

    GLuint vs = 0;
    GLuint fs = 0;
    if (!compile(gl33::kVertexShader, kVertexShaderSrc, vs)) {
        return false;
    }
    if (!compile(gl33::kFragmentShader, kFragmentShaderSrc, fs)) {
        impl_->gl.DeleteShader(vs);
        return false;
    }

    shaderProgram_ = impl_->gl.CreateProgram();
    impl_->gl.AttachShader(shaderProgram_, vs);
    impl_->gl.AttachShader(shaderProgram_, fs);
    impl_->gl.LinkProgram(shaderProgram_);

    impl_->gl.DeleteShader(vs);
    impl_->gl.DeleteShader(fs);

    GLint linkOk = 0;
    impl_->gl.GetProgramiv(shaderProgram_, gl33::kLinkStatus, &linkOk);
    if (linkOk == GL_FALSE) {
        char logBuf[1024]{};
        impl_->gl.GetProgramInfoLog(shaderProgram_, sizeof(logBuf), nullptr, logBuf);
        lastError_ = std::string("Erreur link shader GLSL: ") + logBuf;
        impl_->gl.DeleteProgram(shaderProgram_);
        shaderProgram_ = 0;
        return false;
    }

    locTexture_ = impl_->gl.GetUniformLocation(shaderProgram_, "uTexture");
    locZoom_ = impl_->gl.GetUniformLocation(shaderProgram_, "uZoom");
    locPivot_ = impl_->gl.GetUniformLocation(shaderProgram_, "uPivot");
    locTexelSize_ = impl_->gl.GetUniformLocation(shaderProgram_, "uTexelSize");
    locSharpen_ = impl_->gl.GetUniformLocation(shaderProgram_, "uSharpen");
    return true;
}

bool VideoEngine::createQuadGeometry() {
    // Coordonnees normalisees + UV (0,0 en bas-gauche FBO -> 0,0 en haut-gauche ImGui)
    static constexpr std::array<float, 24> kQuadVertices = {
        -1.0f, -1.0f, 0.0f, 0.0f,
         1.0f, -1.0f, 1.0f, 0.0f,
         1.0f,  1.0f, 1.0f, 1.0f,
        -1.0f, -1.0f, 0.0f, 0.0f,
         1.0f,  1.0f, 1.0f, 1.0f,
        -1.0f,  1.0f, 0.0f, 1.0f
    };

    impl_->gl.GenVertexArrays(1, &vao_);
    impl_->gl.GenBuffers(1, &vbo_);

    impl_->gl.BindVertexArray(vao_);
    impl_->gl.BindBuffer(gl33::kArrayBuffer, vbo_);
    impl_->gl.BufferData(
        gl33::kArrayBuffer,
        static_cast<gl33::GLsizeiptr>(sizeof(kQuadVertices)),
        kQuadVertices.data(),
        gl33::kStaticDraw
    );

    impl_->gl.EnableVertexAttribArray(0);
    impl_->gl.VertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float), nullptr);
    impl_->gl.EnableVertexAttribArray(1);
    impl_->gl.VertexAttribPointer(
        1,
        2,
        GL_FLOAT,
        GL_FALSE,
        4 * sizeof(float),
        reinterpret_cast<const void*>(2 * sizeof(float))
    );

    impl_->gl.BindVertexArray(0);
    return true;
}

bool VideoEngine::ensureFramebufferSize(uint32_t width, uint32_t height) {
    width = std::clamp(width, 64u, 1920u);
    height = std::clamp(height, 64u, 1080u);

    if (fbo_ != 0 && outputTexture_ != 0 && outputWidth_ == width && outputHeight_ == height) {
        return true;
    }

    outputWidth_ = width;
    outputHeight_ = height;

    if (outputTexture_ == 0) {
        glGenTextures(1, &outputTexture_);
    }
    glBindTexture(GL_TEXTURE_2D, outputTexture_);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, static_cast<GLint>(gl33::kClampToEdge));
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, static_cast<GLint>(gl33::kClampToEdge));
    glTexImage2D(
        GL_TEXTURE_2D,
        0,
        GL_RGBA8,
        static_cast<GLsizei>(outputWidth_),
        static_cast<GLsizei>(outputHeight_),
        0,
        GL_RGBA,
        GL_UNSIGNED_BYTE,
        nullptr
    );

    if (fbo_ == 0) {
        impl_->gl.GenFramebuffers(1, &fbo_);
    }
    impl_->gl.BindFramebuffer(gl33::kFramebuffer, fbo_);
    impl_->gl.FramebufferTexture2D(
        gl33::kFramebuffer,
        gl33::kColorAttachment0,
        GL_TEXTURE_2D,
        outputTexture_,
        0
    );

    const GLenum status = impl_->gl.CheckFramebufferStatus(gl33::kFramebuffer);
    impl_->gl.BindFramebuffer(gl33::kFramebuffer, 0);

    if (status != gl33::kFramebufferComplete) {
        lastError_ = "Framebuffer OpenGL incomplet.";
        return false;
    }
    return true;
}

bool VideoEngine::uploadRgbaPixels(const uint8_t* pixels, uint32_t width, uint32_t height) {
    if (pixels == nullptr || width == 0 || height == 0 ||
        width > maxTextureDimension_ || height > maxTextureDimension_) {
        return false;
    }

    glBindTexture(GL_TEXTURE_2D, inputTexture_);

    // Sauvegarde et reinitialise l'etat d'unpack OpenGL (Dear ImGui peut modifier GL_UNPACK_ROW_LENGTH)
    GLint prevAlignment = 4;
    GLint prevRowLength = 0;
    GLint prevSkipRows = 0;
    GLint prevSkipPixels = 0;
    glGetIntegerv(GL_UNPACK_ALIGNMENT, &prevAlignment);
    glGetIntegerv(GL_UNPACK_ROW_LENGTH, &prevRowLength);
    glGetIntegerv(GL_UNPACK_SKIP_ROWS, &prevSkipRows);
    glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &prevSkipPixels);

    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
    glPixelStorei(GL_UNPACK_SKIP_ROWS, 0);
    glPixelStorei(GL_UNPACK_SKIP_PIXELS, 0);

    if (width != sourceWidth_ || height != sourceHeight_) {
        sourceWidth_ = width;
        sourceHeight_ = height;
        glTexImage2D(
            GL_TEXTURE_2D,
            0,
            GL_RGBA8,
            static_cast<GLsizei>(width),
            static_cast<GLsizei>(height),
            0,
            GL_RGBA,
            GL_UNSIGNED_BYTE,
            pixels
        );
    } else {
        glTexSubImage2D(
            GL_TEXTURE_2D,
            0,
            0,
            0,
            static_cast<GLsizei>(width),
            static_cast<GLsizei>(height),
            GL_RGBA,
            GL_UNSIGNED_BYTE,
            pixels
        );
    }

    glPixelStorei(GL_UNPACK_SKIP_PIXELS, prevSkipPixels);
    glPixelStorei(GL_UNPACK_SKIP_ROWS, prevSkipRows);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, prevRowLength);
    glPixelStorei(GL_UNPACK_ALIGNMENT, prevAlignment);
    return true;
}

bool VideoEngine::uploadFrame(const sony::LiveviewFrame& frame) {
    if (!initialized_) {
        return false;
    }

    if (frame.isJpeg) {
        if (frame.jpegData.empty()) {
            return false;
        }
        int w = 0;
        int h = 0;
        int channels = 0;
        stbi_set_flip_vertically_on_load(0);
        unsigned char* decoded = stbi_load_from_memory(
            frame.jpegData.data(),
            static_cast<int>(frame.jpegData.size()),
            &w,
            &h,
            &channels,
            4 // Force RGBA8 (4 octets/pixel) quel que soit le format JPEG source
        );
        if (decoded == nullptr || w <= 0 || h <= 0) {
            if (decoded != nullptr) {
                stbi_image_free(decoded);
            }
            return false;
        }

        const bool uploaded = uploadRgbaPixels(decoded, static_cast<uint32_t>(w), static_cast<uint32_t>(h));
        stbi_image_free(decoded);
        if (uploaded) {
            hasFrameUploaded_ = true;
        }
        return uploaded;
    }

    if (frame.width == 0 || frame.height == 0 ||
        frame.width > maxTextureDimension_ || frame.height > maxTextureDimension_) {
        return false;
    }
    const size_t requiredBytes =
        static_cast<size_t>(frame.width) * static_cast<size_t>(frame.height) * 4u;
    if (frame.rgbaData.size() < requiredBytes) {
        return false;
    }

    if (!uploadRgbaPixels(frame.rgbaData.data(), frame.width, frame.height)) {
        return false;
    }
    hasFrameUploaded_ = true;
    return true;
}

void VideoEngine::renderPass(float dtSec) {
    if (!initialized_) {
        return;
    }

    interpolator_.update(dtSec);

    impl_->gl.BindFramebuffer(gl33::kFramebuffer, fbo_);
    glViewport(0, 0, static_cast<GLsizei>(outputWidth_), static_cast<GLsizei>(outputHeight_));
    glClearColor(0.06f, 0.07f, 0.09f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);

    impl_->gl.UseProgram(shaderProgram_);
    impl_->gl.ActiveTexture(gl33::kTexture0);
    glBindTexture(GL_TEXTURE_2D, inputTexture_);

    impl_->gl.Uniform1i(locTexture_, 0);
    impl_->gl.Uniform1f(locZoom_, interpolator_.getCurrentZoom());
    impl_->gl.Uniform2f(locPivot_, interpolator_.getCurrentPivotX(), interpolator_.getCurrentPivotY());
    impl_->gl.Uniform2f(
        locTexelSize_,
        sourceWidth_ > 0 ? 1.0f / static_cast<float>(sourceWidth_) : 1.0f / 1280.0f,
        sourceHeight_ > 0 ? 1.0f / static_cast<float>(sourceHeight_) : 1.0f / 720.0f
    );
    impl_->gl.Uniform1f(locSharpen_, sharpenAmount_);

    impl_->gl.BindVertexArray(vao_);
    glDrawArrays(GL_TRIANGLES, 0, 6);
    impl_->gl.BindVertexArray(0);

    impl_->gl.UseProgram(0);
    impl_->gl.BindFramebuffer(gl33::kFramebuffer, 0);
}

} // namespace video
