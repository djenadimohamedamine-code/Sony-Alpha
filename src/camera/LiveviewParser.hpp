#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace sony {

/**
 * @brief Represente une image Liveview prete pour le rendu OpenGL.
 *
 * Supporte aussi bien les trames JPEG issues du flux binaire Sony Wi-Fi
 * que les trames RGBA generees localement en mode Simulation.
 */
struct LiveviewFrame {
    std::vector<uint8_t> jpegData;
    std::vector<uint8_t> rgbaData;
    uint32_t width = 0;
    uint32_t height = 0;
    uint64_t frameIndex = 0;
    uint16_t sequenceNumber = 0;
    uint32_t timestampMs = 0;
    bool isJpeg = true;
};

/**
 * @brief Statistiques de reception et de synchronisation du parseur Liveview.
 */
struct LiveviewStats {
    uint64_t framesReceived = 0;
    uint64_t resyncCount = 0;
    double fps = 0.0;
    bool streamConnected = false;
};

/**
 * @brief Parseur multithread du flux binaire Sony Camera Remote API Liveview.
 *
 * Lit en streaming HTTP le flux continu compose de paquets :
 *   - Common Header (8 octets) : 0xFF | payloadType (0x01=JPEG, 0x02=FrameInfo) | seq(2) | ts(4)
 *   - Payload Header (128 octets) : 0x24 0x35 0x68 0x79 ("$5hy") | jpegSize(3 BE) | padding(1) | reserved(120)
 *   - Payload Data (jpegSize octets) + Padding Data (padding octets)
 *
 * Utilise un double-buffering par echange O(1) sous mutex afin d'alimenter
 * le thread OpenGL 60 FPS sans copie lourde ni blocage reseau.
 */
class LiveviewParser {
public:
    LiveviewParser() = default;
    ~LiveviewParser();

    LiveviewParser(const LiveviewParser&) = delete;
    LiveviewParser& operator=(const LiveviewParser&) = delete;

    /**
     * @brief Demarre le thread de lecture HTTP du flux Liveview Sony.
     */
    void startStream(const std::string& streamUrl);

    /**
     * @brief Arrete proprement le thread de streaming et vide le tampon interne.
     */
    void stopStream();

    /**
     * @brief Indique si le thread de streaming est actif.
     */
    bool isRunning() const noexcept { return running_.load(std::memory_order_acquire); }

    /**
     * @brief Injecte des octets bruts dans la machine a etats Sony Liveview.
     * Peut etre appele par le client HTTP ou directement pour des tests hors-ligne.
     */
    void feedBytes(const uint8_t* data, size_t length);

    /**
     * @brief Publie directement une trame RGBA (utilise par le mode Simulation).
     */
    void pushSimulatedRgbaFrame(std::vector<uint8_t>&& rgba, uint32_t width, uint32_t height);

    /**
     * @brief Verifie de maniere lock-free si une nouvelle trame est disponible.
     */
    bool hasNewFrame() const noexcept { return hasNewFrame_.load(std::memory_order_acquire); }

    /**
     * @brief Recupere la derniere trame publiee par echange de buffers O(1).
     * @return true si une nouvelle trame a ete recuperee, false sinon.
     */
    bool consumeLatestFrame(LiveviewFrame& outFrame);

    /**
     * @brief Retourne les statistiques courantes du flux.
     */
    LiveviewStats getStats() const;

private:
    enum class ParseState {
        WaitingHeaders,
        WaitingPayload
    };

    void streamLoop(std::string streamUrl);
    void publishJpegFrame(const uint8_t* jpegPtr, size_t jpegSize, uint16_t seq, uint32_t ts);
    void updateFpsCounter();
    void compactRxBuffer();

    static bool parseHttpUrl(
        const std::string& url,
        std::string& outHostPort,
        std::string& outPathAndQuery
    );

    // Etat du thread reseau
    std::atomic<bool> running_{false};
    std::atomic<bool> streamConnected_{false};
    std::thread streamThread_;

    // Tampon de reception TCP/HTTP et machine a etats binaire
    std::vector<uint8_t> rxBuffer_;
    size_t rxReadPos_ = 0;
    ParseState parseState_ = ParseState::WaitingHeaders;
    uint8_t pendingPayloadType_ = 0;
    uint16_t pendingSequence_ = 0;
    uint32_t pendingTimestamp_ = 0;
    uint32_t pendingPayloadSize_ = 0;
    uint8_t pendingPaddingSize_ = 0;

    // Double-buffering producteur -> consommateur OpenGL
    mutable std::mutex frameMutex_;
    LiveviewFrame backFrame_;
    LiveviewFrame frontFrame_;
    std::atomic<bool> hasNewFrame_{false};
    uint64_t nextFrameIndex_ = 1;

    // Metriques FPS & resynchronisation
    mutable std::mutex statsMutex_;
    uint64_t framesReceived_ = 0;
    uint64_t resyncCount_ = 0;
    double currentFps_ = 0.0;
    uint64_t fpsWindowFrames_ = 0;
    std::chrono::steady_clock::time_point fpsWindowStart_ = std::chrono::steady_clock::now();
};

} // namespace sony
