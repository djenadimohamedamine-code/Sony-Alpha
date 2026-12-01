#include "camera/LiveviewParser.hpp"

#include <httplib.h>

#include <algorithm>
#include <cstring>

namespace sony {

namespace {

constexpr size_t kCommonHeaderSize = 8;
constexpr size_t kPayloadHeaderSize = 128;
constexpr size_t kCombinedHeaderSize = kCommonHeaderSize + kPayloadHeaderSize;
constexpr uint32_t kMaxPayloadSizeBytes = 8u * 1024u * 1024u;

constexpr uint8_t kCommonStartByte = 0xFF;
constexpr uint8_t kPayloadTypeJpeg = 0x01;
constexpr uint8_t kPayloadTypeFrameInfo = 0x02;

constexpr uint8_t kPayloadMagic[4] = {0x24, 0x35, 0x68, 0x79}; // "$5hy"

bool isValidCommonAndPayloadHeader(const uint8_t* ptr) {
    if (ptr[0] != kCommonStartByte) {
        return false;
    }
    if (ptr[1] != kPayloadTypeJpeg && ptr[1] != kPayloadTypeFrameInfo) {
        return false;
    }
    return std::memcmp(ptr + kCommonHeaderSize, kPayloadMagic, sizeof(kPayloadMagic)) == 0;
}

} // namespace

LiveviewParser::~LiveviewParser() {
    stopStream();
}

void LiveviewParser::startStream(const std::string& streamUrl) {
    stopStream();

    if (streamUrl.empty()) {
        return;
    }

    rxBuffer_.clear();
    rxReadPos_ = 0;
    parseState_ = ParseState::WaitingHeaders;
    {
        std::lock_guard<std::mutex> lock(statsMutex_);
        fpsWindowFrames_ = 0;
        fpsWindowStart_ = std::chrono::steady_clock::now();
        currentFps_ = 0.0;
    }

    running_.store(true, std::memory_order_release);
    streamThread_ = std::thread(&LiveviewParser::streamLoop, this, streamUrl);
}

void LiveviewParser::stopStream() {
    running_.store(false, std::memory_order_release);
    streamConnected_.store(false, std::memory_order_release);
    if (streamThread_.joinable()) {
        streamThread_.join();
    }
    rxBuffer_.clear();
    rxReadPos_ = 0;
    parseState_ = ParseState::WaitingHeaders;
}

bool LiveviewParser::parseHttpUrl(
    const std::string& url,
    std::string& outHostPort,
    std::string& outPathAndQuery
) {
    constexpr const char* kHttpPrefix = "http://";
    size_t pos = 0;
    if (url.rfind(kHttpPrefix, 0) == 0) {
        pos = std::strlen(kHttpPrefix);
    }

    const size_t slashPos = url.find('/', pos);
    if (slashPos == std::string::npos) {
        outHostPort = url.substr(pos);
        outPathAndQuery = "/";
    } else {
        outHostPort = url.substr(pos, slashPos - pos);
        outPathAndQuery = url.substr(slashPos);
    }
    return !outHostPort.empty();
}

void LiveviewParser::streamLoop(std::string streamUrl) {
    std::string hostPort;
    std::string pathAndQuery;
    if (!parseHttpUrl(streamUrl, hostPort, pathAndQuery)) {
        running_.store(false, std::memory_order_release);
        return;
    }

    while (running_.load(std::memory_order_acquire)) {
        httplib::Client client("http://" + hostPort);
        client.set_connection_timeout(2, 0);
        client.set_read_timeout(2, 0);
        client.set_keep_alive(true);

        auto responseHandler = [this](const httplib::Response& res) {
            const bool ok = (res.status >= 200 && res.status < 300);
            streamConnected_.store(ok, std::memory_order_release);
            return ok && running_.load(std::memory_order_acquire);
        };

        auto contentReceiver = [this](const char* data, size_t dataLength) {
            if (!running_.load(std::memory_order_acquire)) {
                return false;
            }
            if (data != nullptr && dataLength > 0) {
                feedBytes(reinterpret_cast<const uint8_t*>(data), dataLength);
            }
            return running_.load(std::memory_order_acquire);
        };

        auto result = client.Get(pathAndQuery, responseHandler, contentReceiver);
        streamConnected_.store(false, std::memory_order_release);

        if (!running_.load(std::memory_order_acquire)) {
            break;
        }

        // Petite pause avant reconnexion au flux Liveview en cas de coupure Wi-Fi
        (void)result;
        std::this_thread::sleep_for(std::chrono::milliseconds(250));
        rxBuffer_.clear();
        rxReadPos_ = 0;
        parseState_ = ParseState::WaitingHeaders;
    }
}

void LiveviewParser::feedBytes(const uint8_t* data, size_t length) {
    if (data == nullptr || length == 0) {
        return;
    }

    rxBuffer_.insert(rxBuffer_.end(), data, data + length);

    while (true) {
        const size_t available = rxBuffer_.size() - rxReadPos_;

        if (parseState_ == ParseState::WaitingHeaders) {
            if (available < kCombinedHeaderSize) {
                break;
            }

            const uint8_t* ptr = rxBuffer_.data() + rxReadPos_;

            // Verification stricte : Common Header (0xFF + 0x01/0x02) + Payload Magic ("$5hy")
            if (!isValidCommonAndPayloadHeader(ptr)) {
                // Resynchronisation : recherche du prochain octet 0xFF valide
                size_t searchOffset = 1;
                bool foundCandidate = false;
                while (rxReadPos_ + searchOffset + kCombinedHeaderSize <= rxBuffer_.size()) {
                    if (isValidCommonAndPayloadHeader(rxBuffer_.data() + rxReadPos_ + searchOffset)) {
                        foundCandidate = true;
                        break;
                    }
                    ++searchOffset;
                }

                if (!foundCandidate) {
                    // Conserve au maximum (kCombinedHeaderSize - 1) octets en fin de buffer
                    const size_t safeAdvance =
                        (available >= kCombinedHeaderSize) ? (available - (kCombinedHeaderSize - 1)) : 0;
                    if (safeAdvance > 0) {
                        rxReadPos_ += safeAdvance;
                        std::lock_guard<std::mutex> lock(statsMutex_);
                        ++resyncCount_;
                    }
                    break;
                }

                rxReadPos_ += searchOffset;
                {
                    std::lock_guard<std::mutex> lock(statsMutex_);
                    ++resyncCount_;
                }
                continue;
            }

            // Extraction du Common Header (8 octets)
            pendingPayloadType_ = ptr[1];
            pendingSequence_ = static_cast<uint16_t>((ptr[2] << 8) | ptr[3]);
            pendingTimestamp_ =
                (static_cast<uint32_t>(ptr[4]) << 24) |
                (static_cast<uint32_t>(ptr[5]) << 16) |
                (static_cast<uint32_t>(ptr[6]) << 8) |
                static_cast<uint32_t>(ptr[7]);

            // Extraction du Payload Header (128 octets) : taille JPEG sur 3 octets Big-Endian
            const uint8_t* payloadHdr = ptr + kCommonHeaderSize;
            pendingPayloadSize_ =
                (static_cast<uint32_t>(payloadHdr[4]) << 16) |
                (static_cast<uint32_t>(payloadHdr[5]) << 8) |
                static_cast<uint32_t>(payloadHdr[6]);
            pendingPaddingSize_ = payloadHdr[7];

            if (pendingPayloadSize_ == 0 || pendingPayloadSize_ > kMaxPayloadSizeBytes) {
                rxReadPos_ += 1;
                std::lock_guard<std::mutex> lock(statsMutex_);
                ++resyncCount_;
                continue;
            }

            rxReadPos_ += kCombinedHeaderSize;
            parseState_ = ParseState::WaitingPayload;
        }

        if (parseState_ == ParseState::WaitingPayload) {
            const size_t currentAvailable = rxBuffer_.size() - rxReadPos_;
            const size_t totalNeeded = static_cast<size_t>(pendingPayloadSize_) + pendingPaddingSize_;

            if (currentAvailable < totalNeeded) {
                break;
            }

            const uint8_t* payloadPtr = rxBuffer_.data() + rxReadPos_;
            if (pendingPayloadType_ == kPayloadTypeJpeg && pendingPayloadSize_ >= 4) {
                // Verifie la signature SOI JPEG (0xFF 0xD8) pour eviter toute trame corrompue
                if (payloadPtr[0] == 0xFF && payloadPtr[1] == 0xD8) {
                    publishJpegFrame(payloadPtr, pendingPayloadSize_, pendingSequence_, pendingTimestamp_);
                } else {
                    std::lock_guard<std::mutex> lock(statsMutex_);
                    ++resyncCount_;
                }
            }

            rxReadPos_ += totalNeeded;
            parseState_ = ParseState::WaitingHeaders;
        }
    }

    compactRxBuffer();
}

void LiveviewParser::compactRxBuffer() {
    if (rxReadPos_ == 0) {
        return;
    }
    if (rxReadPos_ >= rxBuffer_.size()) {
        rxBuffer_.clear();
        rxReadPos_ = 0;
    } else if (rxReadPos_ >= 65536) {
        const size_t remaining = rxBuffer_.size() - rxReadPos_;
        std::memmove(rxBuffer_.data(), rxBuffer_.data() + rxReadPos_, remaining);
        rxBuffer_.resize(remaining);
        rxReadPos_ = 0;
    }
}

void LiveviewParser::publishJpegFrame(const uint8_t* jpegPtr, size_t jpegSize, uint16_t seq, uint32_t ts) {
    backFrame_.jpegData.assign(jpegPtr, jpegPtr + jpegSize);
    backFrame_.rgbaData.clear();
    backFrame_.width = 0;
    backFrame_.height = 0;
    backFrame_.sequenceNumber = seq;
    backFrame_.timestampMs = ts;
    backFrame_.isJpeg = true;

    {
        std::lock_guard<std::mutex> lock(frameMutex_);
        backFrame_.frameIndex = nextFrameIndex_++;
        std::swap(backFrame_, frontFrame_);
        hasNewFrame_.store(true, std::memory_order_release);
    }

    updateFpsCounter();
}

void LiveviewParser::pushSimulatedRgbaFrame(std::vector<uint8_t>&& rgba, uint32_t width, uint32_t height) {
    streamConnected_.store(true, std::memory_order_release);

    backFrame_.jpegData.clear();
    backFrame_.rgbaData = std::move(rgba);
    backFrame_.width = width;
    backFrame_.height = height;
    backFrame_.isJpeg = false;

    const auto nowMs = static_cast<uint32_t>(
        std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()
        ).count()
    );
    backFrame_.timestampMs = nowMs;

    {
        std::lock_guard<std::mutex> lock(frameMutex_);
        backFrame_.sequenceNumber = static_cast<uint16_t>(nextFrameIndex_ & 0xFFFFu);
        backFrame_.frameIndex = nextFrameIndex_++;
        std::swap(backFrame_, frontFrame_);
        hasNewFrame_.store(true, std::memory_order_release);
    }

    updateFpsCounter();
}

void LiveviewParser::updateFpsCounter() {
    std::lock_guard<std::mutex> lock(statsMutex_);
    ++framesReceived_;
    ++fpsWindowFrames_;

    const auto now = std::chrono::steady_clock::now();
    const double elapsedSec = std::chrono::duration<double>(now - fpsWindowStart_).count();
    if (elapsedSec >= 1.0) {
        currentFps_ = static_cast<double>(fpsWindowFrames_) / elapsedSec;
        fpsWindowFrames_ = 0;
        fpsWindowStart_ = now;
    }
}

bool LiveviewParser::consumeLatestFrame(LiveviewFrame& outFrame) {
    if (!hasNewFrame_.load(std::memory_order_acquire)) {
        return false;
    }

    std::lock_guard<std::mutex> lock(frameMutex_);
    if (!hasNewFrame_.load(std::memory_order_relaxed)) {
        return false;
    }
    std::swap(outFrame, frontFrame_);
    hasNewFrame_.store(false, std::memory_order_release);
    return true;
}

LiveviewStats LiveviewParser::getStats() const {
    LiveviewStats stats;
    {
        std::lock_guard<std::mutex> lock(statsMutex_);
        stats.framesReceived = framesReceived_;
        stats.resyncCount = resyncCount_;
        stats.fps = currentFps_;
    }
    stats.streamConnected = streamConnected_.load(std::memory_order_acquire);
    return stats;
}

} // namespace sony
