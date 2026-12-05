#include "camera/SonyWifiController.hpp"

#include <winsock2.h>
#include <ws2tcpip.h>

#include <httplib.h>
#include <nlohmann/json.hpp>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <iomanip>
#include <sstream>

namespace sony {

using json = nlohmann::json;

namespace {

class WinsockGuard {
public:
    WinsockGuard() {
        WSADATA wsaData{};
        initialized_ = (WSAStartup(MAKEWORD(2, 2), &wsaData) == 0);
    }
    ~WinsockGuard() {
        if (initialized_) {
            WSACleanup();
        }
    }
    bool isOk() const noexcept { return initialized_; }

private:
    bool initialized_ = false;
};

WinsockGuard& ensureWinsock() {
    static WinsockGuard guard;
    return guard;
}

std::string extractXmlTagValue(const std::string& xml, const std::string& tagName) {
    const std::string openTag = "<" + tagName;
    const std::string closeTag = "</" + tagName + ">";
    const size_t start = xml.find(openTag);
    if (start == std::string::npos) {
        return {};
    }
    const size_t gt = xml.find('>', start);
    if (gt == std::string::npos) {
        return {};
    }
    const size_t end = xml.find(closeTag, gt + 1);
    if (end == std::string::npos) {
        return {};
    }
    return xml.substr(gt + 1, end - (gt + 1));
}

bool parseHostPortPathFromUrl(
    const std::string& url,
    std::string& outHost,
    int& outPort,
    std::string& outPath
) {
    constexpr const char* kPrefix = "http://";
    size_t pos = (url.rfind(kPrefix, 0) == 0) ? std::strlen(kPrefix) : 0;
    const size_t slashPos = url.find('/', pos);
    const std::string hostPort =
        (slashPos == std::string::npos) ? url.substr(pos) : url.substr(pos, slashPos - pos);
    outPath = (slashPos == std::string::npos) ? "/" : url.substr(slashPos);

    const size_t colonPos = hostPort.find(':');
    if (colonPos == std::string::npos) {
        outHost = hostPort;
        outPort = 80;
    } else {
        outHost = hostPort.substr(0, colonPos);
        try {
            outPort = std::stoi(hostPort.substr(colonPos + 1));
        } catch (...) {
            outPort = 80;
        }
    }
    return !outHost.empty();
}

std::string formatIsoTimestamp() {
    using namespace std::chrono;
    const auto now = system_clock::now();
    const auto t = system_clock::to_time_t(now);
    std::tm localTm{};
    localtime_s(&localTm, &t);
    char buf[16]{};
    std::snprintf(buf, sizeof(buf), "%02d:%02d:%02d", localTm.tm_hour, localTm.tm_min, localTm.tm_sec);
    return std::string(buf);
}

uint8_t clampByte(double v) {
    if (v <= 0.0) return 0;
    if (v >= 255.0) return 255;
    return static_cast<uint8_t>(v);
}

// Dessine un rectangle simple dans le buffer RGBA de simulation
void drawSimRect(
    std::vector<uint8_t>& rgba,
    uint32_t w,
    uint32_t h,
    int x0,
    int y0,
    int x1,
    int y1,
    uint8_t r,
    uint8_t g,
    uint8_t b
) {
    x0 = std::clamp(x0, 0, static_cast<int>(w) - 1);
    x1 = std::clamp(x1, 0, static_cast<int>(w) - 1);
    y0 = std::clamp(y0, 0, static_cast<int>(h) - 1);
    y1 = std::clamp(y1, 0, static_cast<int>(h) - 1);
    for (int y = y0; y <= y1; ++y) {
        uint8_t* row = rgba.data() + (static_cast<size_t>(y) * w * 4);
        for (int x = x0; x <= x1; ++x) {
            row[x * 4 + 0] = r;
            row[x * 4 + 1] = g;
            row[x * 4 + 2] = b;
            row[x * 4 + 3] = 255;
        }
    }
}

} // namespace

SonyWifiController::SonyWifiController() {
    ensureWinsock();
    bleController_.setStateCallback(
        [this](BleConnectionState bleState,
               const std::string& statusText,
               const std::string& deviceName,
               const std::vector<BleDiscoveredDevice>& devices) {
            std::lock_guard<std::mutex> lock(stateMutex_);
            state_.bleState = bleState;
            state_.bleStatusText = statusText;
            state_.bleDeviceName = deviceName;
            state_.bleDiscoveredDevices = devices;
        }
    );
    bleController_.setLogCallback([this](const std::string& msg) {
        appendLog(msg);
    });
    cmdThread_ = std::thread(&SonyWifiController::commandWorkerLoop, this);
    appendLog("Controleur Sony ILCE-7RM3 initialise (Wi-Fi + BLE RMT-P1BT).");
}

SonyWifiController::~SonyWifiController() {
    bleController_.setStateCallback({});
    bleController_.setLogCallback({});
    bleController_.disconnect();
    disconnect();
    {
        std::lock_guard<std::mutex> lock(cmdMutex_);
        cmdWorkerStop_.store(true, std::memory_order_release);
    }
    cmdCv_.notify_all();
    if (cmdThread_.joinable()) {
        cmdThread_.join();
    }
}

void SonyWifiController::startBleScan() {
    bleController_.startScan();
}

void SonyWifiController::connectBleDevice(uint64_t bluetoothAddress) {
    bleController_.connectToDevice(bluetoothAddress);
}

void SonyWifiController::disconnectBle() {
    if (getSnapshot().timedZoomRunning) {
        stopTimedZoom();
    }
    bleController_.disconnect();
}

void SonyWifiController::setBleZoomSpeed(uint8_t speed) {
    const uint8_t clamped = SonyBleController::clampSpeed(speed);
    std::lock_guard<std::mutex> lock(stateMutex_);
    state_.bleZoomSpeed = clamped;
}

void SonyWifiController::enqueueCommand(std::function<void()> task) {
    {
        std::lock_guard<std::mutex> lock(cmdMutex_);
        if (cmdWorkerStop_.load(std::memory_order_acquire)) {
            return;
        }
        cmdQueue_.push(std::move(task));
    }
    cmdCv_.notify_one();
}

void SonyWifiController::commandWorkerLoop() {
    while (true) {
        std::function<void()> task;
        {
            std::unique_lock<std::mutex> lock(cmdMutex_);
            cmdCv_.wait(lock, [this]() {
                return cmdWorkerStop_.load(std::memory_order_acquire) || !cmdQueue_.empty();
            });
            if (cmdWorkerStop_.load(std::memory_order_acquire) && cmdQueue_.empty()) {
                break;
            }
            task = std::move(cmdQueue_.front());
            cmdQueue_.pop();
        }
        if (task) {
            task();
        }
    }
}

void SonyWifiController::appendLog(const std::string& entry) {
    std::lock_guard<std::mutex> lock(stateMutex_);
    state_.recentLogs.push_back("[" + formatIsoTimestamp() + "] " + entry);
    if (state_.recentLogs.size() > 50) {
        state_.recentLogs.erase(state_.recentLogs.begin());
    }
}

std::string SonyWifiController::fetchHttpText(
    const std::string& host,
    int port,
    const std::string& path,
    int timeoutMs
) {
    httplib::Client client(host, port);
    const int sec = timeoutMs / 1000;
    const int usec = (timeoutMs % 1000) * 1000;
    client.set_connection_timeout(sec, usec);
    client.set_read_timeout(sec, usec);

    auto res = client.Get(path);
    if (res && res->status >= 200 && res->status < 300) {
        return res->body;
    }
    return {};
}

std::optional<SsdpDiscoveryResult> SonyWifiController::discoverCamera(int timeoutMs) {
    if (!ensureWinsock().isOk()) {
        appendLog("SSDP erreur : Winsock2 non initialise.");
        return std::nullopt;
    }

    SOCKET sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (sock == INVALID_SOCKET) {
        appendLog("SSDP erreur : impossible de creer le socket UDP.");
        return std::nullopt;
    }

    DWORD timeout = static_cast<DWORD>(std::max(250, timeoutMs));
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&timeout), sizeof(timeout));

    int ttl = 2;
    setsockopt(sock, IPPROTO_IP, IP_MULTICAST_TTL, reinterpret_cast<const char*>(&ttl), sizeof(ttl));

    sockaddr_in localAddr{};
    localAddr.sin_family = AF_INET;
    localAddr.sin_addr.s_addr = htonl(INADDR_ANY);
    localAddr.sin_port = 0;
    bind(sock, reinterpret_cast<const sockaddr*>(&localAddr), sizeof(localAddr));

    sockaddr_in mcastAddr{};
    mcastAddr.sin_family = AF_INET;
    mcastAddr.sin_port = htons(1900);
    inet_pton(AF_INET, "239.255.255.250", &mcastAddr.sin_addr);

    const std::string msearch =
        "M-SEARCH * HTTP/1.1\r\n"
        "HOST: 239.255.255.250:1900\r\n"
        "MAN: \"ssdp:discover\"\r\n"
        "MX: 1\r\n"
        "ST: urn:schemas-sony-com:service:ScalarWebAPI:1\r\n"
        "\r\n";

    sendto(
        sock,
        msearch.data(),
        static_cast<int>(msearch.size()),
        0,
        reinterpret_cast<const sockaddr*>(&mcastAddr),
        sizeof(mcastAddr)
    );

    char buffer[4096]{};
    sockaddr_in senderAddr{};
    int senderLen = sizeof(senderAddr);
    const int received = recvfrom(
        sock,
        buffer,
        static_cast<int>(sizeof(buffer) - 1),
        0,
        reinterpret_cast<sockaddr*>(&senderAddr),
        &senderLen
    );
    closesocket(sock);

    if (received <= 0) {
        appendLog("SSDP : aucune Sony a7R III detectee sur le reseau.");
        return std::nullopt;
    }

    std::string response(buffer, static_cast<size_t>(received));
    std::string locationUrl;
    std::istringstream iss(response);
    std::string line;
    while (std::getline(iss, line)) {
        std::string lowerLine = line;
        std::transform(lowerLine.begin(), lowerLine.end(), lowerLine.begin(), [](unsigned char c) {
            return static_cast<char>(std::tolower(c));
        });
        if (lowerLine.rfind("location:", 0) == 0) {
            locationUrl = line.substr(9);
            while (!locationUrl.empty() && (locationUrl.front() == ' ' || locationUrl.front() == '\t')) {
                locationUrl.erase(locationUrl.begin());
            }
            while (!locationUrl.empty() && (locationUrl.back() == '\r' || locationUrl.back() == '\n' || locationUrl.back() == ' ')) {
                locationUrl.pop_back();
            }
            break;
        }
    }

    if (locationUrl.empty()) {
        return std::nullopt;
    }

    std::string descHost;
    int descPort = 80;
    std::string descPath;
    if (!parseHostPortPathFromUrl(locationUrl, descHost, descPort, descPath)) {
        return std::nullopt;
    }

    SsdpDiscoveryResult result;
    result.ipAddress = descHost;
    result.port = 8080;
    result.cameraServiceUrl = "http://" + descHost + ":8080/sony/camera";

    const std::string xml = fetchHttpText(descHost, descPort, descPath, 1500);
    if (!xml.empty()) {
        std::string friendly = extractXmlTagValue(xml, "friendlyName");
        if (!friendly.empty()) {
            result.friendlyName = friendly;
        }

        // Recherche de l'actionListUrl pour le service camera ScalarWebAPI
        const std::string actionUrl = extractXmlTagValue(xml, "av:X_ScalarWebAPI_ActionList_URL");
        if (!actionUrl.empty()) {
            std::string svcHost;
            int svcPort = 8080;
            std::string svcPath;
            if (parseHostPortPathFromUrl(actionUrl, svcHost, svcPort, svcPath)) {
                result.ipAddress = svcHost;
                result.port = svcPort;
                if (!svcPath.empty() && svcPath.back() == '/') {
                    svcPath.pop_back();
                }
                result.cameraServiceUrl = "http://" + svcHost + ":" + std::to_string(svcPort) + svcPath + "/camera";
            }
        }
    }

    appendLog("SSDP : camera trouvee -> " + result.cameraServiceUrl);
    return result;
}

void SonyWifiController::stopAllWorkers() {
    sessionActive_.store(false, std::memory_order_release);
    stopRequested_.store(true, std::memory_order_release);
    simActive_.store(false, std::memory_order_release);
    simZoomMoving_.store(false, std::memory_order_release);
    simZoomDirection_.store(0, std::memory_order_release);

    stopTimedZoom();
    liveviewParser_.stopStream();

    if (connectThread_.joinable()) {
        connectThread_.join();
    }
    if (eventThread_.joinable()) {
        eventThread_.join();
    }
    if (simulationThread_.joinable()) {
        simulationThread_.join();
    }

    {
        std::lock_guard<std::mutex> lock(cmdMutex_);
        std::queue<std::function<void()>> empty;
        std::swap(cmdQueue_, empty);
    }

    stopRequested_.store(false, std::memory_order_release);
}

void SonyWifiController::connectAsync(
    const std::string& ipAddress,
    int port,
    bool autoSimFallback,
    bool runSsdpFirst
) {
    stopAllWorkers();

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.connectionState = ConnectionState::Connecting;
        state_.cameraIp = ipAddress;
        state_.cameraPort = port;
        state_.statusText = runSsdpFirst ? "Scan SSDP en cours..." : ("Connexion a " + ipAddress + "...");
    }

    connectThread_ = std::thread(
        &SonyWifiController::connectWorker,
        this,
        ipAddress,
        port,
        autoSimFallback,
        runSsdpFirst
    );
}

void SonyWifiController::connectWorker(
    std::string ipAddress,
    int port,
    bool autoSimFallback,
    bool runSsdpFirst
) {
    if (runSsdpFirst) {
        auto discovered = discoverCamera(1500);
        if (discovered.has_value()) {
            ipAddress = discovered->ipAddress;
            port = discovered->port;
            std::string host;
            int p = port;
            std::string path;
            if (parseHostPortPathFromUrl(discovered->cameraServiceUrl, host, p, path)) {
                if (initializeRealCameraSession(host, p, path)) {
                    return;
                }
            }
        }
    }

    if (!stopRequested_.load(std::memory_order_acquire)) {
        // Tente le port configure (8080 par defaut) puis le port alternatif 10000
        if (initializeRealCameraSession(ipAddress, port, "/sony/camera")) {
            return;
        }
        if (port != 10000 && !stopRequested_.load(std::memory_order_acquire)) {
            if (initializeRealCameraSession(ipAddress, 10000, "/sony/camera")) {
                return;
            }
        }
    }

    if (stopRequested_.load(std::memory_order_acquire)) {
        return;
    }

    if (autoSimFallback) {
        appendLog("Aucune a7R III accessible en Wi-Fi -> bascule en Mode Simulation.");
        {
            std::lock_guard<std::mutex> lock(stateMutex_);
            state_.connectionState = ConnectionState::Simulated;
            state_.statusText = "Simulation Active (a7R III non detectee)";
            state_.liveviewActive = true;
            state_.batteryPercent = 84;
            state_.cameraStatus = "IDLE";
            state_.latencyMs = 11.4;
        }
        simActive_.store(true, std::memory_order_release);
        sessionActive_.store(true, std::memory_order_release);
        simulationThread_ = std::thread(&SonyWifiController::simulationLoop, this);
    } else {
        sessionActive_.store(false, std::memory_order_release);
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.connectionState = ConnectionState::Disconnected;
        state_.statusText = "Echec connexion (" + ipAddress + ")";
    }
}

bool SonyWifiController::initializeRealCameraSession(
    const std::string& host,
    int port,
    const std::string& rpcPath
) {
    {
        std::lock_guard<std::mutex> lock(endpointMutex_);
        activeHost_ = host;
        activePort_ = port;
        activeRpcPath_ = rpcPath;
    }

    appendLog("Tentative JSON-RPC sur http://" + host + ":" + std::to_string(port) + rpcPath);

    // 1. startRecMode (indispensable avant startLiveview / actZoom sur Sony Camera Remote API)
    auto recModeRes = sendJsonRpc("startRecMode", "[]", 1200);
    if (!recModeRes.ok) {
        // Teste au moins getVersions pour confirmer que le serveur JSON-RPC existe
        auto verRes = sendJsonRpc("getVersions", "[]", 1200);
        if (!verRes.ok) {
            return false;
        }
    }

    // 2. startLiveview -> recupere l'URL binaire Liveview
    auto lvRes = sendJsonRpc("startLiveview", "[]", 2000);
    std::string liveviewUrl;
    if (lvRes.ok) {
        try {
            auto parsed = json::parse(lvRes.rawJson);
            if (parsed.contains("result") && parsed["result"].is_array() && !parsed["result"].empty()) {
                if (parsed["result"][0].is_string()) {
                    liveviewUrl = parsed["result"][0].get<std::string>();
                }
            }
        } catch (...) {
        }
    }

    if (liveviewUrl.empty()) {
        liveviewUrl = "http://" + host + ":" + std::to_string(port) + "/liveview/liveviewstream";
    }

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.connectionState = ConnectionState::Connected;
        state_.cameraIp = host;
        state_.cameraPort = port;
        state_.cameraEndpointUrl = "http://" + host + ":" + std::to_string(port) + rpcPath;
        state_.liveviewUrl = liveviewUrl;
        state_.liveviewActive = true;
        state_.statusText = "Connecte Wi-Fi (" + host + ":" + std::to_string(port) + ")";
        state_.latencyMs = lvRes.ok ? lvRes.latencyMs : recModeRes.latencyMs;
    }

    appendLog("Session Sony active. Liveview: " + liveviewUrl);

    // 3. Recupere les plages reelles d'exposition supportees par l'objectif / mode molette
    refreshExposureCandidates();

    // 4. Demarre le parseur binaire MJPEG Liveview dans son thread dedie
    sessionActive_.store(true, std::memory_order_release);
    liveviewParser_.startStream(liveviewUrl);

    // 5. Demarre le thread de polling getEvent
    eventThread_ = std::thread(&SonyWifiController::eventPollingLoop, this);
    return true;
}

void SonyWifiController::refreshExposureCandidates() {
    auto fRes = sendJsonRpc("getAvailableFNumber", "[]", 1200);
    if (fRes.ok) {
        try {
            auto parsed = json::parse(fRes.rawJson);
            if (parsed.contains("result") && parsed["result"].is_array()) {
                std::lock_guard<std::mutex> lock(stateMutex_);
                if (!parsed["result"].empty() && parsed["result"][0].is_string()) {
                    state_.currentFNumber = parsed["result"][0].get<std::string>();
                }
                if (parsed["result"].size() > 1 && parsed["result"][1].is_array()) {
                    std::vector<std::string> list;
                    for (const auto& v : parsed["result"][1]) {
                        if (v.is_string()) list.push_back(v.get<std::string>());
                    }
                    if (!list.empty()) state_.fNumberCandidates = std::move(list);
                }
            }
        } catch (...) {
        }
    } else {
        appendLog("getAvailableFNumber refuse (" + fRes.errorMessage + ") — molette en A/M ?");
    }

    auto isoRes = sendJsonRpc("getAvailableIsoSpeedRate", "[]", 1200);
    if (isoRes.ok) {
        try {
            auto parsed = json::parse(isoRes.rawJson);
            if (parsed.contains("result") && parsed["result"].is_array()) {
                std::lock_guard<std::mutex> lock(stateMutex_);
                if (!parsed["result"].empty() && parsed["result"][0].is_string()) {
                    state_.currentIso = parsed["result"][0].get<std::string>();
                }
                if (parsed["result"].size() > 1 && parsed["result"][1].is_array()) {
                    std::vector<std::string> list;
                    for (const auto& v : parsed["result"][1]) {
                        if (v.is_string()) list.push_back(v.get<std::string>());
                    }
                    if (!list.empty()) state_.isoCandidates = std::move(list);
                }
            }
        } catch (...) {
        }
    }

    auto spdRes = sendJsonRpc("getAvailableShutterSpeed", "[]", 1200);
    if (spdRes.ok) {
        try {
            auto parsed = json::parse(spdRes.rawJson);
            if (parsed.contains("result") && parsed["result"].is_array()) {
                std::lock_guard<std::mutex> lock(stateMutex_);
                if (!parsed["result"].empty() && parsed["result"][0].is_string()) {
                    state_.currentShutterSpeed = parsed["result"][0].get<std::string>();
                }
                if (parsed["result"].size() > 1 && parsed["result"][1].is_array()) {
                    std::vector<std::string> list;
                    for (const auto& v : parsed["result"][1]) {
                        if (v.is_string()) list.push_back(v.get<std::string>());
                    }
                    if (!list.empty()) state_.shutterSpeedCandidates = std::move(list);
                }
            }
        } catch (...) {
        }
    }
}

void SonyWifiController::startSimulationMode(const std::string& reason) {
    stopAllWorkers();

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.connectionState = ConnectionState::Simulated;
        state_.statusText = reason;
        state_.cameraEndpointUrl = "virtual://ilce-7rm3/sony/camera";
        state_.liveviewUrl = "virtual://ilce-7rm3/liveview";
        state_.liveviewActive = true;
        state_.batteryPercent = 86;
        state_.cameraStatus = "IDLE";
        state_.latencyMs = 9.5;
    }

    appendLog(reason);
    simActive_.store(true, std::memory_order_release);
    sessionActive_.store(true, std::memory_order_release);
    simulationThread_ = std::thread(&SonyWifiController::simulationLoop, this);
}

void SonyWifiController::disconnect() {
    const bool wasConnected = (getSnapshot().connectionState == ConnectionState::Connected);

    // Desactive immediatement la session avant tout arret de workers pour empecher
    // tout envoi tardif de commande actZoom pendant ou apres la deconnexion.
    sessionActive_.store(false, std::memory_order_release);
    stopRequested_.store(true, std::memory_order_release);

    if (wasConnected) {
        sendJsonRpc("stopLiveview", "[]", 800);
    }
    stopAllWorkers();

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.connectionState = ConnectionState::Disconnected;
        state_.statusText = "Deconnecte";
        state_.liveviewActive = false;
        state_.isRecording = false;
        recActive_.store(false, std::memory_order_release);
    }
    appendLog("Deconnexion propre effectuee.");
}

SonyWifiController::RpcResult SonyWifiController::sendJsonRpc(
    const std::string& method,
    const std::string& paramsJsonArray,
    int readTimeoutMs
) {
    RpcResult result;

    if (simActive_.load(std::memory_order_acquire)) {
        result.ok = true;
        result.latencyMs = 8.0 + static_cast<double>(rpcRequestId_.load() % 5);
        result.rawJson = R"({"id":1,"result":[0]})";
        return result;
    }

    std::string host;
    int port = 8080;
    std::string path;
    {
        std::lock_guard<std::mutex> lock(endpointMutex_);
        host = activeHost_;
        port = activePort_;
        path = activeRpcPath_;
    }

    const int reqId = rpcRequestId_.fetch_add(1, std::memory_order_relaxed);
    const std::string payload =
        "{\"method\":\"" + method + "\",\"params\":" + paramsJsonArray +
        ",\"id\":" + std::to_string(reqId) + ",\"version\":\"1.0\"}";

    httplib::Client client(host, port);
    client.set_connection_timeout(1, 500000);
    const int sec = readTimeoutMs / 1000;
    const int usec = (readTimeoutMs % 1000) * 1000;
    client.set_read_timeout(sec, usec);

    const auto t0 = std::chrono::steady_clock::now();
    auto res = client.Post(path, payload, "application/json");
    const auto t1 = std::chrono::steady_clock::now();
    result.latencyMs = std::chrono::duration<double, std::milli>(t1 - t0).count();

    if (!res) {
        result.errorMessage = "HTTP transport error";
        return result;
    }

    result.rawJson = res->body;
    if (res->status < 200 || res->status >= 300) {
        result.errorMessage = "HTTP " + std::to_string(res->status);
        return result;
    }

    try {
        auto parsed = json::parse(res->body);
        if (parsed.contains("error") && !parsed["error"].is_null()) {
            result.errorMessage = parsed["error"].dump();
            return result;
        }
        result.ok = true;
    } catch (const std::exception& e) {
        result.errorMessage = e.what();
    }
    return result;
}

void SonyWifiController::eventPollingLoop() {
    bool firstSnapshot = true;
    int consecutiveFailures = 0;

    while (!stopRequested_.load(std::memory_order_acquire)) {
        const std::string params = firstSnapshot ? "[false]" : "[true]";
        auto res = sendJsonRpc("getEvent", params, firstSnapshot ? 2000 : 12000);

        if (stopRequested_.load(std::memory_order_acquire)) {
            break;
        }

        if (res.ok) {
            firstSnapshot = false;
            consecutiveFailures = 0;
            parseGetEventResponse(res.rawJson);

            std::lock_guard<std::mutex> lock(stateMutex_);
            state_.latencyMs = res.latencyMs;
            if (state_.connectionState != ConnectionState::Connected) {
                state_.connectionState = ConnectionState::Connected;
                state_.statusText = "Connecte Wi-Fi (" + state_.cameraIp + ")";
            }
        } else {
            ++consecutiveFailures;
            if (consecutiveFailures >= 3) {
                {
                    std::lock_guard<std::mutex> lock(stateMutex_);
                    state_.connectionState = ConnectionState::Connecting;
                    state_.statusText = "Reconnexion Wi-Fi...";
                }
                appendLog("Perte signal getEvent -> tentative reconnexion...");
                std::this_thread::sleep_for(std::chrono::milliseconds(800));
                firstSnapshot = true;
            }
        }

        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
}

void SonyWifiController::parseGetEventResponse(const std::string& rawJson) {
    try {
        auto root = json::parse(rawJson);
        if (!root.contains("result") || !root["result"].is_array()) {
            return;
        }

        std::lock_guard<std::mutex> lock(stateMutex_);
        for (const auto& item : root["result"]) {
            if (!item.is_object() || !item.contains("type") || !item["type"].is_string()) {
                continue;
            }
            const std::string type = item["type"].get<std::string>();

            if (type == "cameraStatus" && item.contains("cameraStatus") && item["cameraStatus"].is_string()) {
                state_.cameraStatus = item["cameraStatus"].get<std::string>();
                const bool recordingNow = (state_.cameraStatus == "MovieRecording");
                if (recordingNow && !state_.isRecording) {
                    recStartTime_ = std::chrono::steady_clock::now();
                }
                state_.isRecording = recordingNow;
                recActive_.store(recordingNow, std::memory_order_release);
            } else if (type == "liveviewStatus" && item.contains("liveviewStatus") && item["liveviewStatus"].is_boolean()) {
                state_.liveviewActive = item["liveviewStatus"].get<bool>();
            } else if (type == "zoomInformation" || type == "zoomPosition") {
                if (item.contains("zoomPosition") && item["zoomPosition"].is_number()) {
                    state_.zoomPercent = std::clamp(item["zoomPosition"].get<float>(), 0.0f, 100.0f);
                }
            } else if (type == "batteryInfo" && item.contains("batteryInfo") && item["batteryInfo"].is_array()) {
                for (const auto& b : item["batteryInfo"]) {
                    if (!b.is_object()) continue;
                    if (b.contains("levelNumer") && b.contains("levelDenom") &&
                        b["levelNumer"].is_number() && b["levelDenom"].is_number()) {
                        const double denom = b["levelDenom"].get<double>();
                        if (denom > 0.0) {
                            state_.batteryPercent = static_cast<int>(
                                std::round((b["levelNumer"].get<double>() / denom) * 100.0)
                            );
                        }
                    } else if (b.contains("percent") && b["percent"].is_number()) {
                        state_.batteryPercent = b["percent"].get<int>();
                    }
                    break;
                }
            } else if (type == "isoSpeedRate") {
                if (item.contains("currentIsoSpeedRate") && item["currentIsoSpeedRate"].is_string()) {
                    state_.currentIso = item["currentIsoSpeedRate"].get<std::string>();
                }
                if (item.contains("isoSpeedRateCandidates") && item["isoSpeedRateCandidates"].is_array()) {
                    std::vector<std::string> list;
                    for (const auto& v : item["isoSpeedRateCandidates"]) {
                        if (v.is_string()) list.push_back(v.get<std::string>());
                    }
                    if (!list.empty()) state_.isoCandidates = std::move(list);
                }
            } else if (type == "fNumber") {
                if (item.contains("currentFNumber") && item["currentFNumber"].is_string()) {
                    state_.currentFNumber = item["currentFNumber"].get<std::string>();
                }
                if (item.contains("fNumberCandidates") && item["fNumberCandidates"].is_array()) {
                    std::vector<std::string> list;
                    for (const auto& v : item["fNumberCandidates"]) {
                        if (v.is_string()) list.push_back(v.get<std::string>());
                    }
                    if (!list.empty()) state_.fNumberCandidates = std::move(list);
                }
            } else if (type == "shutterSpeed") {
                if (item.contains("currentShutterSpeed") && item["currentShutterSpeed"].is_string()) {
                    state_.currentShutterSpeed = item["currentShutterSpeed"].get<std::string>();
                }
                if (item.contains("shutterSpeedCandidates") && item["shutterSpeedCandidates"].is_array()) {
                    std::vector<std::string> list;
                    for (const auto& v : item["shutterSpeedCandidates"]) {
                        if (v.is_string()) list.push_back(v.get<std::string>());
                    }
                    if (!list.empty()) state_.shutterSpeedCandidates = std::move(list);
                }
            } else if (type == "touchAFPosition") {
                if (item.contains("currentSet") && item["currentSet"].is_boolean()) {
                    state_.touchAFSet = item["currentSet"].get<bool>();
                }
                if (item.contains("currentTouchCoordinates") && item["currentTouchCoordinates"].is_array() &&
                    item["currentTouchCoordinates"].size() >= 2) {
                    state_.touchAFX = item["currentTouchCoordinates"][0].get<double>();
                    state_.touchAFY = item["currentTouchCoordinates"][1].get<double>();
                }
            }
        }
    } catch (...) {
    }
}

void SonyWifiController::setSimulatedZoomClamped(float newZoom) {
    std::lock_guard<std::mutex> lock(stateMutex_);
    state_.zoomPercent = std::clamp(newZoom, 0.0f, 100.0f);
}

void SonyWifiController::actZoom(ZoomDirection direction, ZoomMovement movement) {
    const bool bleConnected = bleController_.isConnected();
    const bool simActive = simActive_.load(std::memory_order_acquire);
    const bool wifiActive =
        sessionActive_.load(std::memory_order_acquire) &&
        !stopRequested_.load(std::memory_order_acquire);

    if (!bleConnected && !simActive && !wifiActive) {
        appendLog("Zoom BLE requis : cliquez sur Scanner BLE (ou activez Wi-Fi / Simulation).");
        return;
    }

    {
        std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
        lastZoomDir_ = direction;
    }

    const bool zoomIn = (direction == ZoomDirection::In);
    const uint8_t speed = getSnapshot().bleZoomSpeed;

    if (bleConnected) {
        if (movement == ZoomMovement::Start) {
            (void)bleController_.sendZoomStart(zoomIn, speed);
        } else if (movement == ZoomMovement::Stop) {
            (void)bleController_.sendZoomStop(zoomIn);
        } else {
            (void)bleController_.sendZoomOneShot(zoomIn, speed, 150);
        }
        return;
    }

    const std::string dirStr = zoomIn ? "in" : "out";
    std::string moveStr = "1shot";
    if (movement == ZoomMovement::Start) moveStr = "start";
    else if (movement == ZoomMovement::Stop) moveStr = "stop";

    if (simActive) {
        if (movement == ZoomMovement::Start) {
            simZoomDirection_.store(zoomIn ? 1 : -1, std::memory_order_release);
            simZoomMoving_.store(true, std::memory_order_release);
        } else if (movement == ZoomMovement::Stop) {
            simZoomMoving_.store(false, std::memory_order_release);
            simZoomDirection_.store(0, std::memory_order_release);
        } else {
            const float delta = zoomIn ? 3.5f : -3.5f;
            setSimulatedZoomClamped(getSnapshot().zoomPercent + delta);
        }
        char hexBuf[64]{};
        const uint8_t clamped = SonyBleController::clampSpeed(speed);
        if (movement == ZoomMovement::Start) {
            std::snprintf(hexBuf, sizeof(hexBuf), "SIM BLE TX [02 %02X %02X]", zoomIn ? 0x45 : 0x47, clamped);
        } else if (movement == ZoomMovement::Stop) {
            std::snprintf(hexBuf, sizeof(hexBuf), "SIM BLE TX [02 %02X 00]", zoomIn ? 0x44 : 0x46);
        } else {
            std::snprintf(hexBuf, sizeof(hexBuf), "SIM BLE 1-Shot [02 %02X %02X] -> [02 %02X 00]",
                          zoomIn ? 0x45 : 0x47, clamped, zoomIn ? 0x44 : 0x46);
        }
        appendLog(hexBuf);
        return;
    }

    const std::string params = "[\"" + dirStr + "\",\"" + moveStr + "\"]";
    enqueueCommand([this, params, dirStr, moveStr]() {
        if (!sessionActive_.load(std::memory_order_acquire) ||
            stopRequested_.load(std::memory_order_acquire)) {
            return;
        }
        auto res = sendJsonRpc("actZoom", params, 1500);
        if (res.ok) {
            appendLog("actZoom([\"" + dirStr + "\", \"" + moveStr + "\"]) OK (" +
                      std::to_string(static_cast<int>(res.latencyMs)) + " ms)");
        } else {
            appendLog("actZoom Wi-Fi erreur: " + res.errorMessage + " (astuce: utilisez Scanner BLE)");
        }
    });
}

void SonyWifiController::startTimedZoom(const TimedZoomRequest& request) {
    const bool bleConnected = bleController_.isConnected();
    const bool simActive = simActive_.load(std::memory_order_acquire);
    const bool wifiActive =
        sessionActive_.load(std::memory_order_acquire) &&
        !stopRequested_.load(std::memory_order_acquire);

    if (!bleConnected && !simActive && !wifiActive) {
        appendLog("Sequenceur BLE : connectez la camera en Bluetooth BLE ou activez la Simulation.");
        return;
    }

    stopTimedZoom();

    TimedZoomRequest adjustedReq = request;
    adjustedReq.bleSpeed = SonyBleController::clampSpeed(request.bleSpeed);
    setBleZoomSpeed(adjustedReq.bleSpeed);

    uint64_t gen = 0;
    {
        std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
        gen = ++zoomSeqGeneration_;
        zoomSeqRunning_ = true;
        zoomSeqMotorActive_ = false;
        lastZoomDir_ = adjustedReq.direction;
    }

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        char speedBuf[16]{};
        std::snprintf(speedBuf, sizeof(speedBuf), "[0x%02X] ", adjustedReq.bleSpeed);
        state_.timedZoomRunning = true;
        state_.timedZoomProgress = 0.0f;
        state_.timedZoomLabel =
            std::string(adjustedReq.direction == ZoomDirection::In ? "BLE Push-In " : "BLE Pull-Out ") +
            speedBuf +
            (adjustedReq.mode == TimedZoomMode::PulseTrain ? "(Impulsions)" : "(Continu)");
    }

    zoomSeqThread_ = std::thread(&SonyWifiController::timedZoomWorker, this, adjustedReq, gen);
}

void SonyWifiController::stopTimedZoom() {
    {
        std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
        ++zoomSeqGeneration_;
    }
    zoomSeqCv_.notify_all();

    if (zoomSeqThread_.joinable()) {
        zoomSeqThread_.join();
    }

    bool shouldSendStop = false;
    ZoomDirection dirToStop = ZoomDirection::In;
    {
        std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
        shouldSendStop = zoomSeqMotorActive_;
        dirToStop = lastZoomDir_;
        zoomSeqRunning_ = false;
        zoomSeqMotorActive_ = false;
    }

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.timedZoomRunning = false;
        state_.timedZoomProgress = 0.0f;
        state_.timedZoomLabel.clear();
    }

    const bool canSendStop =
        bleController_.isConnected() ||
        simActive_.load(std::memory_order_acquire) ||
        (sessionActive_.load(std::memory_order_acquire) && !stopRequested_.load(std::memory_order_acquire));

    if (shouldSendStop && canSendStop) {
        actZoom(dirToStop, ZoomMovement::Stop);
    }
}

void SonyWifiController::timedZoomWorker(TimedZoomRequest request, uint64_t sequenceId) {
    const float totalSec = std::clamp(request.durationSec, 0.5f, 15.0f);
    const auto startTime = std::chrono::steady_clock::now();
    const auto totalDur = std::chrono::duration<double>(totalSec);

    auto canRun = [this]() {
        return bleController_.isConnected() ||
               simActive_.load(std::memory_order_acquire) ||
               (sessionActive_.load(std::memory_order_acquire) && !stopRequested_.load(std::memory_order_acquire));
    };

    auto shouldAbortLocked = [this, sequenceId, &canRun]() {
        return !canRun() || zoomSeqGeneration_ != sequenceId;
    };

    auto shouldAbort = [this, &shouldAbortLocked]() {
        std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
        return shouldAbortLocked();
    };

    auto sendZoomStep = [this, &request](ZoomMovement movement) {
        if (bleController_.isConnected()) {
            const bool zoomIn = (request.direction == ZoomDirection::In);
            if (movement == ZoomMovement::Start) {
                (void)bleController_.sendZoomStart(zoomIn, request.bleSpeed);
            } else if (movement == ZoomMovement::Stop) {
                (void)bleController_.sendZoomStop(zoomIn);
            }
            return;
        }
        actZoom(request.direction, movement);
    };

    auto stopMotorIfActive = [this, &canRun, &sendZoomStep]() {
        bool wasMotorActive = false;
        {
            std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
            wasMotorActive = zoomSeqMotorActive_;
            zoomSeqMotorActive_ = false;
        }
        if (wasMotorActive && canRun()) {
            sendZoomStep(ZoomMovement::Stop);
        }
    };

    char startMsg[96]{};
    std::snprintf(
        startMsg,
        sizeof(startMsg),
        "Sequenceur Zoom demarre : %s %.1fs (vitesse 0x%02X)",
        request.direction == ZoomDirection::In ? "Push-In" : "Pull-Out",
        totalSec,
        request.bleSpeed
    );
    appendLog(startMsg);

    if (request.mode == TimedZoomMode::ContinuousSweep) {
        if (!shouldAbort()) {
            {
                std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
                lastZoomDir_ = request.direction;
                zoomSeqMotorActive_ = true;
            }
            sendZoomStep(ZoomMovement::Start);
        }

        while (!shouldAbort()) {
            const auto elapsed = std::chrono::steady_clock::now() - startTime;
            const double progress = std::clamp(elapsed / totalDur, 0.0, 1.0);
            const auto snap = getSnapshot();

            {
                std::lock_guard<std::mutex> lock(stateMutex_);
                state_.timedZoomProgress = static_cast<float>(progress);
            }

            if (progress >= 1.0) {
                break;
            }

            // En mode simulation uniquement (ou si cible % explicite demandee hors BLE), arrete sur seuil zoomPercent
            if (simActive_.load(std::memory_order_acquire) && !bleController_.isConnected()) {
                if (request.useTargetPercent) {
                    if (request.direction == ZoomDirection::In && snap.zoomPercent >= request.targetPercent) break;
                    if (request.direction == ZoomDirection::Out && snap.zoomPercent <= request.targetPercent) break;
                } else {
                    if (request.direction == ZoomDirection::In && snap.zoomPercent >= 99.8f) break;
                    if (request.direction == ZoomDirection::Out && snap.zoomPercent <= 0.2f) break;
                }
            }

            std::unique_lock<std::mutex> lk(zoomSeqMutex_);
            zoomSeqCv_.wait_for(lk, std::chrono::milliseconds(20), [&]() { return shouldAbortLocked(); });
        }

        stopMotorIfActive();
    } else {
        // Mode train d'impulsions programmees (PulseTrain) pour travelling ultra-lent
        const int onMs = std::clamp(request.pulseOnMs, 30, 500);
        const int offMs = std::clamp(request.pulseOffMs, 30, 1000);

        while (!shouldAbort()) {
            const auto elapsed = std::chrono::steady_clock::now() - startTime;
            const double progress = std::clamp(elapsed / totalDur, 0.0, 1.0);
            if (progress >= 1.0) {
                break;
            }

            {
                std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
                lastZoomDir_ = request.direction;
                zoomSeqMotorActive_ = true;
            }
            sendZoomStep(ZoomMovement::Start);

            {
                std::unique_lock<std::mutex> lk(zoomSeqMutex_);
                zoomSeqCv_.wait_for(lk, std::chrono::milliseconds(onMs), [&]() { return shouldAbortLocked(); });
            }

            stopMotorIfActive();

            if (shouldAbort()) {
                break;
            }

            const auto nowElapsed = std::chrono::steady_clock::now() - startTime;
            const double nowProgress = std::clamp(nowElapsed / totalDur, 0.0, 1.0);
            {
                std::lock_guard<std::mutex> lock(stateMutex_);
                state_.timedZoomProgress = static_cast<float>(nowProgress);
            }

            if (simActive_.load(std::memory_order_acquire) && !bleController_.isConnected()) {
                const auto snap = getSnapshot();
                if (request.direction == ZoomDirection::In && snap.zoomPercent >= 99.8f) break;
                if (request.direction == ZoomDirection::Out && snap.zoomPercent <= 0.2f) break;
            }

            std::unique_lock<std::mutex> lk(zoomSeqMutex_);
            zoomSeqCv_.wait_for(lk, std::chrono::milliseconds(offMs), [&]() { return shouldAbortLocked(); });
        }

        stopMotorIfActive();
    }

    bool finishedNormally = false;
    {
        std::lock_guard<std::mutex> seqLock(zoomSeqMutex_);
        if (zoomSeqGeneration_ == sequenceId) {
            zoomSeqRunning_ = false;
            finishedNormally = true;
        }
    }

    if (finishedNormally) {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.timedZoomRunning = false;
        state_.timedZoomProgress = 0.0f;
        state_.timedZoomLabel.clear();
    }
    appendLog("Sequenceur Zoom termine.");
}

void SonyWifiController::setTouchAFPosition(double normX, double normY) {
    const double cx = std::clamp(normX, 0.0, 100.0);
    const double cy = std::clamp(normY, 0.0, 100.0);

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.touchAFSet = true;
        state_.touchAFX = cx;
        state_.touchAFY = cy;
    }

    if (simActive_.load(std::memory_order_acquire)) {
        appendLog("SIM setTouchAFPosition(" + std::to_string(static_cast<int>(cx)) + "%, " +
                  std::to_string(static_cast<int>(cy)) + "%)");
        return;
    }

    std::ostringstream oss;
    oss << std::fixed << std::setprecision(1) << "[" << cx << "," << cy << "]";
    const std::string params = oss.str();

    enqueueCommand([this, params]() {
        auto res = sendJsonRpc("setTouchAFPosition", params, 2000);
        appendLog(res.ok ? ("TouchAF OK " + params) : ("TouchAF erreur: " + res.errorMessage));
    });
}

void SonyWifiController::cancelTouchAFPosition() {
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.touchAFSet = false;
    }
    if (simActive_.load(std::memory_order_acquire)) {
        appendLog("SIM cancelTouchAFPosition()");
        return;
    }
    enqueueCommand([this]() {
        sendJsonRpc("cancelTouchAFPosition", "[]", 1500);
    });
}

void SonyWifiController::setIsoSpeedRate(const std::string& iso) {
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.currentIso = iso;
    }
    if (simActive_.load(std::memory_order_acquire)) {
        appendLog("SIM setIsoSpeedRate(" + iso + ")");
        return;
    }
    enqueueCommand([this, iso]() {
        auto res = sendJsonRpc("setIsoSpeedRate", "[\"" + iso + "\"]", 1500);
        appendLog(res.ok ? ("ISO -> " + iso) : ("ISO erreur: " + res.errorMessage));
    });
}

void SonyWifiController::setFNumber(const std::string& fNumber) {
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.currentFNumber = fNumber;
    }
    if (simActive_.load(std::memory_order_acquire)) {
        appendLog("SIM setFNumber(f/" + fNumber + ")");
        return;
    }
    enqueueCommand([this, fNumber]() {
        auto res = sendJsonRpc("setFNumber", "[\"" + fNumber + "\"]", 1500);
        appendLog(res.ok ? ("Ouverture -> f/" + fNumber) : ("Ouverture erreur: " + res.errorMessage));
    });
}

void SonyWifiController::setShutterSpeed(const std::string& shutterSpeed) {
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.currentShutterSpeed = shutterSpeed;
    }
    if (simActive_.load(std::memory_order_acquire)) {
        appendLog("SIM setShutterSpeed(" + shutterSpeed + ")");
        return;
    }
    enqueueCommand([this, shutterSpeed]() {
        auto res = sendJsonRpc("setShutterSpeed", "[\"" + shutterSpeed + "\"]", 1500);
        appendLog(res.ok ? ("Vitesse -> " + shutterSpeed) : ("Vitesse erreur: " + res.errorMessage));
    });
}

void SonyWifiController::startMovieRec() {
    if (simActive_.load(std::memory_order_acquire)) {
        {
            std::lock_guard<std::mutex> lock(stateMutex_);
            state_.isRecording = true;
            state_.cameraStatus = "MovieRecording";
            state_.recordingElapsedSec = 0.0;
            recStartTime_ = std::chrono::steady_clock::now();
            recActive_.store(true, std::memory_order_release);
        }
        appendLog("SIM startMovieRec() -> REC ON");
        return;
    }

    enqueueCommand([this]() {
        auto res = sendJsonRpc("startMovieRec", "[]", 2000);
        if (res.ok) {
            {
                std::lock_guard<std::mutex> lock(stateMutex_);
                state_.isRecording = true;
                state_.cameraStatus = "MovieRecording";
                recStartTime_ = std::chrono::steady_clock::now();
                recActive_.store(true, std::memory_order_release);
            }
            appendLog("REC demarre sur a7R III.");
        } else {
            appendLog("startMovieRec erreur: " + res.errorMessage);
        }
    });
}

void SonyWifiController::stopMovieRec() {
    if (simActive_.load(std::memory_order_acquire)) {
        {
            std::lock_guard<std::mutex> lock(stateMutex_);
            state_.isRecording = false;
            state_.cameraStatus = "IDLE";
            recActive_.store(false, std::memory_order_release);
        }
        appendLog("SIM stopMovieRec() -> REC OFF");
        return;
    }

    enqueueCommand([this]() {
        auto res = sendJsonRpc("stopMovieRec", "[]", 2000);
        if (res.ok) {
            {
                std::lock_guard<std::mutex> lock(stateMutex_);
                state_.isRecording = false;
                state_.cameraStatus = "IDLE";
                recActive_.store(false, std::memory_order_release);
            }
            appendLog("REC arrete.");
        } else {
            appendLog("stopMovieRec erreur: " + res.errorMessage);
        }
    });
}

void SonyWifiController::toggleMovieRec() {
    if (recActive_.load(std::memory_order_acquire)) {
        stopMovieRec();
    } else {
        startMovieRec();
    }
}

CameraState SonyWifiController::getSnapshot() const {
    CameraState copy;
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        copy = state_;
        if (copy.isRecording) {
            copy.recordingElapsedSec =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - recStartTime_).count();
        }
    }
    const LiveviewStats lvStats = liveviewParser_.getStats();
    copy.streamFps = lvStats.fps;
    copy.framesReceived = lvStats.framesReceived;
    copy.resyncCount = lvStats.resyncCount;
    return copy;
}

bool SonyWifiController::consumeLatestFrame(LiveviewFrame& outFrame) {
    return liveviewParser_.consumeLatestFrame(outFrame);
}

void SonyWifiController::simulationLoop() {
    constexpr uint32_t kSimW = 1280;
    constexpr uint32_t kSimH = 720;

    auto prevTick = std::chrono::steady_clock::now();
    double animTime = 0.0;

    while (!stopRequested_.load(std::memory_order_acquire) &&
           simActive_.load(std::memory_order_acquire)) {
        const auto now = std::chrono::steady_clock::now();
        const double dt = std::clamp(std::chrono::duration<double>(now - prevTick).count(), 0.001, 0.1);
        prevTick = now;
        animTime += dt;

        // Mise a jour fluide du Clear Image Zoom simule (parcours complet 0->100% en ~3.2s)
        if (simZoomMoving_.load(std::memory_order_acquire)) {
            const int dir = simZoomDirection_.load(std::memory_order_acquire);
            if (dir != 0) {
                std::lock_guard<std::mutex> lock(stateMutex_);
                state_.zoomPercent = std::clamp(
                    state_.zoomPercent + static_cast<float>(dir * dt * 31.25),
                    0.0f,
                    100.0f
                );
            }
        }

        float currentZoomPct = 0.0f;
        double afX = 50.0;
        double afY = 50.0;
        bool afSet = false;
        bool isRec = false;
        std::string isoStr;
        {
            std::lock_guard<std::mutex> lock(stateMutex_);
            currentZoomPct = state_.zoomPercent;
            afX = state_.touchAFX;
            afY = state_.touchAFY;
            afSet = state_.touchAFSet;
            isRec = state_.isRecording;
            isoStr = state_.currentIso;
            state_.latencyMs = 9.0 + 2.5 * std::sin(animTime * 1.7);
        }

        // Facteur Clear Image Zoom (1.0x -> 2.0x) applique au capteur virtuel
        const double cizFactor = 1.0 + (static_cast<double>(currentZoomPct) / 100.0);

        // Luminosite legere liee a l'ISO simule
        double exposureGain = 1.0;
        if (isoStr == "100") exposureGain = 0.72;
        else if (isoStr == "200") exposureGain = 0.82;
        else if (isoStr == "400") exposureGain = 0.92;
        else if (isoStr == "1600") exposureGain = 1.12;
        else if (isoStr == "3200") exposureGain = 1.24;
        else if (isoStr == "6400") exposureGain = 1.36;
        else if (isoStr == "12800") exposureGain = 1.48;

        std::vector<uint8_t> rgba(static_cast<size_t>(kSimW) * kSimH * 4);

        const double subjectX = 0.50 + 0.08 * std::sin(animTime * 0.65);
        const double subjectY = 0.50 + 0.03 * std::cos(animTime * 0.9);
        const double lightX = 0.30 + 0.06 * std::cos(animTime * 0.4);
        const double lightY = 0.25;

        for (uint32_t y = 0; y < kSimH; ++y) {
            const double ny = static_cast<double>(y) / static_cast<double>(kSimH);
            // Coordonnees scene apres Clear Image Zoom autour du centre
            const double sy = (ny - 0.5) / cizFactor + 0.5;
            uint8_t* row = rgba.data() + (static_cast<size_t>(y) * kSimW * 4);

            for (uint32_t x = 0; x < kSimW; ++x) {
                const double nx = static_cast<double>(x) / static_cast<double>(kSimW);
                const double sx = (nx - 0.5) / cizFactor + 0.5;

                // Fond studio cyclorama degrade + halo projecteur
                const double dxL = sx - lightX;
                const double dyL = (sy - lightY) * (9.0 / 16.0);
                const double spot = std::exp(-(dxL * dxL + dyL * dyL) * 8.0);

                double r = 24.0 + 38.0 * (1.0 - sy) + 75.0 * spot;
                double g = 28.0 + 44.0 * (1.0 - sy) + 82.0 * spot;
                double b = 38.0 + 58.0 * (1.0 - sy) + 108.0 * spot;

                // Grille studio perspective subtile sur le cyclorama
                const int gx = static_cast<int>(std::floor(sx * 24.0));
                const int gy = static_cast<int>(std::floor(sy * 13.5));
                if (std::abs(sx * 24.0 - gx) < 0.04 || std::abs(sy * 13.5 - gy) < 0.04) {
                    r += 14.0;
                    g += 18.0;
                    b += 26.0;
                }

                // Sujet principal de studio (cible geometrique multicouches pour evaluer zoom & AF)
                const double dsx = sx - subjectX;
                const double dsy = (sy - subjectY) * (9.0 / 16.0);
                const double dist = std::sqrt(dsx * dsx + dsy * dsy);

                if (dist < 0.16) {
                    const double ring = std::sin(dist * 150.0);
                    const double rim = std::clamp((0.16 - dist) / 0.16, 0.0, 1.0);
                    r = 45.0 + 145.0 * rim + (ring > 0.7 ? 35.0 : 0.0);
                    g = 90.0 + 110.0 * rim + (ring > 0.7 ? 45.0 : 0.0);
                    b = 140.0 + 95.0 * rim + (ring > 0.7 ? 55.0 : 0.0);

                    if (dist < 0.032) {
                        // Oeil / point central haute nettete
                        r = 235.0;
                        g = 195.0;
                        b = 110.0;
                    }
                }

                // Deuxieme sujet en arriere-plan (regle des tiers droite)
                const double d2x = sx - 0.74;
                const double d2y = (sy - 0.38) * (9.0 / 16.0);
                const double d2 = std::sqrt(d2x * d2x + d2y * d2y);
                if (d2 < 0.065) {
                    r = 185.0 * (1.0 - d2 * 6.0) + 40.0;
                    g = 85.0;
                    b = 95.0;
                }

                // Bandeau bas mires couleur broadcast compactes (coin bas-gauche)
                if (nx >= 0.03 && nx <= 0.24 && ny >= 0.89 && ny <= 0.94) {
                    const int bar = static_cast<int>(((nx - 0.03) / 0.21) * 7.0);
                    static constexpr uint8_t kBars[7][3] = {
                        {220, 220, 220}, {215, 200, 35}, {35, 200, 210},
                        {40, 195, 65},   {205, 55, 200}, {210, 45, 45},
                        {45, 75, 220}
                    };
                    const int idx = std::clamp(bar, 0, 6);
                    r = kBars[idx][0];
                    g = kBars[idx][1];
                    b = kBars[idx][2];
                }

                row[x * 4 + 0] = clampByte(r * exposureGain);
                row[x * 4 + 1] = clampByte(g * exposureGain);
                row[x * 4 + 2] = clampByte(b * exposureGain);
                row[x * 4 + 3] = 255;
            }
        }

        // Curseur anime de synchro A/V en bas a droite pour valider 30 FPS fluide
        const int barX = 960 + static_cast<int>(120.0 * (0.5 + 0.5 * std::sin(animTime * 4.0)));
        drawSimRect(rgba, kSimW, kSimH, 960, 668, 1230, 676, 35, 42, 55);
        drawSimRect(rgba, kSimW, kSimH, barX, 662, barX + 16, 682, 0, 210, 255);

        // Indicatif Tally REC dans le flux simule
        if (isRec && (static_cast<int>(animTime * 2.0) % 2 == 0)) {
            drawSimRect(rgba, kSimW, kSimH, 38, 36, 54, 52, 235, 40, 40);
        }

        // Petite mire Touch AF simulee sur la trame source
        if (afSet) {
            const int px = static_cast<int>((afX / 100.0) * kSimW);
            const int py = static_cast<int>((afY / 100.0) * kSimH);
            drawSimRect(rgba, kSimW, kSimH, px - 14, py - 2, px + 14, py + 2, 60, 240, 130);
            drawSimRect(rgba, kSimW, kSimH, px - 2, py - 14, px + 2, py + 14, 60, 240, 130);
        }

        liveviewParser_.pushSimulatedRgbaFrame(std::move(rgba), kSimW, kSimH);
        std::this_thread::sleep_for(std::chrono::milliseconds(33)); // ~30 FPS studio
    }
}

void SonyWifiController::logExternal(const std::string& entry) {
    appendLog(entry);
}

} // namespace sony
