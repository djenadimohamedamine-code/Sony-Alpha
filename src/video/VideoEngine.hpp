#pragma once

#include "camera/LiveviewParser.hpp"
#include "video/ZoomInterpolator.hpp"

#include <cstdint>
#include <memory>
#include <string>

namespace video {

enum class OutputResolution {
    HD720,
    FullHD1080
};

/**
 * @brief Moteur de decodage JPEG (stb_image) et rendu GPU OpenGL 3.3 Core.
 *
 * Prend les trames Liveview (JPEG Wi-Fi ou RGBA Simulation), les televerse vers
 * une texture OpenGL source, puis applique un shader GLSL de zoom numerique
 * temps reel autour d'un pivot (X, Y) dans un Framebuffer (FBO) 16:9 stable
 * (1280x720 par defaut, ou 1920x1080 sur demande) pret pour Dear ImGui.
 */
class VideoEngine {
public:
    VideoEngine();
    ~VideoEngine();

    VideoEngine(const VideoEngine&) = delete;
    VideoEngine& operator=(const VideoEngine&) = delete;

    /**
     * @brief Initialise les fonctions OpenGL 3.3, compile les shaders GLSL et cree le FBO.
     */
    bool initialize();

    /**
     * @brief Libere toutes les ressources GPU OpenGL.
     */
    void shutdown();

    /**
     * @brief Definit explicitement la resolution stable du FBO de sortie
     *        (1280x720 par defaut ou 1920x1080 si demande).
     */
    bool setOutputPreset(OutputResolution preset);
    bool setOutputResolution(uint32_t width, uint32_t height);

    /**
     * @brief Met a jour la texture source si la trame contient un JPEG ou du RGBA valide.
     */
    bool uploadFrame(const sony::LiveviewFrame& frame);

    /**
     * @brief Avance l'interpolateur Bezier et rend la passe GLSL dans le FBO de sortie.
     */
    void renderPass(float dtSec);

    ZoomInterpolator& getInterpolator() noexcept { return interpolator_; }
    const ZoomInterpolator& getInterpolator() const noexcept { return interpolator_; }

    uint32_t getOutputTextureId() const noexcept { return outputTexture_; }
    uint32_t getSourceWidth() const noexcept { return sourceWidth_; }
    uint32_t getSourceHeight() const noexcept { return sourceHeight_; }
    uint32_t getOutputWidth() const noexcept { return outputWidth_; }
    uint32_t getOutputHeight() const noexcept { return outputHeight_; }
    bool hasValidTexture() const noexcept { return hasFrameUploaded_; }
    const std::string& getLastError() const noexcept { return lastError_; }

    void setSharpenAmount(float amount) noexcept { sharpenAmount_ = amount; }
    float getSharpenAmount() const noexcept { return sharpenAmount_; }

private:
    bool createShaderProgram();
    bool createQuadGeometry();
    bool ensureFramebufferSize(uint32_t width, uint32_t height);
    bool uploadRgbaPixels(const uint8_t* pixels, uint32_t width, uint32_t height);

    struct Impl;
    std::unique_ptr<Impl> impl_;

    ZoomInterpolator interpolator_;

    uint32_t inputTexture_ = 0;
    uint32_t outputTexture_ = 0;
    uint32_t fbo_ = 0;
    uint32_t vao_ = 0;
    uint32_t vbo_ = 0;
    uint32_t shaderProgram_ = 0;

    int32_t locTexture_ = -1;
    int32_t locZoom_ = -1;
    int32_t locPivot_ = -1;
    int32_t locTexelSize_ = -1;
    int32_t locSharpen_ = -1;

    uint32_t maxTextureDimension_ = 4096;
    uint32_t sourceWidth_ = 0;
    uint32_t sourceHeight_ = 0;
    uint32_t outputWidth_ = 1280;
    uint32_t outputHeight_ = 720;

    bool initialized_ = false;
    bool hasFrameUploaded_ = false;
    float sharpenAmount_ = 0.25f;
    std::string lastError_;
};

} // namespace video
