#include "camera/RcpCameraManager.hpp"
#include "network/WindowsWifiSwitcher.hpp"

#ifdef _WIN32
#include <winsock2.h>
#include <windows.h>
#endif

#include <nlohmann/json.hpp>

#include <algorithm>
#include <chrono>
#include <fstream>

namespace rcp {

using json = nlohmann::json;

std::filesystem::path RcpCameraManager::defaultConfigPath() {
#ifdef _WIN32
    wchar_t modulePath[MAX_PATH]{};
    const DWORD len = GetModuleFileNameW(nullptr, modulePath, MAX_PATH);
    if (len > 0 && len < MAX_PATH) {
        return std::filesystem::path(modulePath).parent_path() / "cameras_config.json";
    }
#endif
    return std::filesystem::current_path() / "cameras_config.json";
}

std::array<RcpCameraSlot, kMaxRcpCameras> RcpCameraManager::makeDefaultSlots() {
    std::array<RcpCameraSlot, kMaxRcpCameras> defaults;
    for (int i = 0; i < kMaxRcpCameras; ++i) {
        defaults[static_cast<size_t>(i)].slotNumber = i + 1;
        defaults[static_cast<size_t>(i)].customName = "CAM " + std::to_string(i + 1);
        defaults[static_cast<size_t>(i)].ssid = "";
        defaults[static_cast<size_t>(i)].password = "";
        defaults[static_cast<size_t>(i)].ipAddress = "192.168.122.1";
        defaults[static_cast<size_t>(i)].port = 8080;
    }
    return defaults;
}

bool RcpCameraManager::saveConfigToFile(
    const std::filesystem::path& filePath,
    const std::array<RcpCameraSlot, kMaxRcpCameras>& slots,
    int lastActiveSlot
) {
    try {
        json root;
        root["version"] = 1;
        root["lastActiveSlot"] = lastActiveSlot;
        json arr = json::array();
        for (int i = 0; i < kMaxRcpCameras; ++i) {
            const auto& slot = slots[static_cast<size_t>(i)];
            arr.push_back({
                {"slot", i + 1},
                {"name", slot.customName.empty() ? ("CAM " + std::to_string(i + 1)) : slot.customName},
                {"ssid", slot.ssid},
                {"password", slot.password},
                {"ip", slot.ipAddress.empty() ? "192.168.122.1" : slot.ipAddress},
                {"port", std::clamp(slot.port, 1, 65535)}
            });
        }
        root["cameras"] = std::move(arr);

        std::ofstream out(filePath, std::ios::binary | std::ios::trunc);
        if (!out.is_open()) {
            return false;
        }
        const std::string serialized = root.dump(2);
        out.write(serialized.data(), static_cast<std::streamsize>(serialized.size()));
        return out.good();
    } catch (...) {
        return false;
    }
}

bool RcpCameraManager::loadConfigFromFile(
    const std::filesystem::path& filePath,
    std::array<RcpCameraSlot, kMaxRcpCameras>& outSlots,
    int* outLastActiveSlot
) {
    outSlots = makeDefaultSlots();
    if (outLastActiveSlot != nullptr) {
        *outLastActiveSlot = -1;
    }

    try {
        std::ifstream in(filePath, std::ios::binary);
        if (!in.is_open()) {
            return false;
        }
        json root = json::parse(in);
        if (outLastActiveSlot != nullptr &&
            root.contains("lastActiveSlot") &&
            root["lastActiveSlot"].is_number_integer()) {
            const int idx = root["lastActiveSlot"].get<int>();
            if (idx >= 0 && idx < kMaxRcpCameras) {
                *outLastActiveSlot = idx;
            }
        }
        if (!root.contains("cameras") || !root["cameras"].is_array()) {
            return false;
        }

        const auto& arr = root["cameras"];
        for (size_t i = 0; i < arr.size() && i < static_cast<size_t>(kMaxRcpCameras); ++i) {
            const auto& item = arr[i];
            if (!item.is_object()) {
                continue;
            }
            auto& slot = outSlots[i];
            slot.slotNumber = static_cast<int>(i) + 1;
            if (item.contains("name") && item["name"].is_string()) {
                const std::string val = item["name"].get<std::string>();
                if (!val.empty()) {
                    slot.customName = val;
                }
            }
            if (item.contains("ssid") && item["ssid"].is_string()) {
                slot.ssid = item["ssid"].get<std::string>();
            }
            if (item.contains("password") && item["password"].is_string()) {
                slot.password = item["password"].get<std::string>();
            }
            if (item.contains("ip") && item["ip"].is_string()) {
                const std::string ip = item["ip"].get<std::string>();
                if (!ip.empty()) {
                    slot.ipAddress = ip;
                }
            }
            if (item.contains("port") && item["port"].is_number_integer()) {
                slot.port = std::clamp(item["port"].get<int>(), 1, 65535);
            }
        }
        return true;
    } catch (...) {
        return false;
    }
}

RcpCameraManager::RcpCameraManager(sony::SonyWifiController* controller)
    : controller_(controller),
      configPath_(defaultConfigPath()),
      slots_(makeDefaultSlots()) {
    if (!loadConfig()) {
        saveConfig();
    }

    // Marque initialement les slots sans SSID comme non configures
    for (int i = 0; i < kMaxRcpCameras; ++i) {
        const size_t idx = static_cast<size_t>(i);
        runtime_[idx].state = slots_[idx].ssid.empty()
            ? RcpSlotState::Unconfigured
            : RcpSlotState::Offline;
        runtime_[idx].detail = slots_[idx].ssid.empty()
            ? "SSID non configure"
            : ("Hors ligne (" + slots_[idx].ssid + ")");
    }

    workerThread_ = std::thread(&RcpCameraManager::workerLoop, this);
}

RcpCameraManager::~RcpCameraManager() {
    shutdown();
}

void RcpCameraManager::shutdown() {
    stopRequested_.store(true, std::memory_order_release);
    switchGeneration_.fetch_add(1, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(workerMutex_);
        hasPendingSwitch_ = false;
    }
    workerCv_.notify_all();
    if (workerThread_.joinable()) {
        workerThread_.join();
    }

    std::lock_guard<std::mutex> scanLock(scanThreadMutex_);
    if (scanThread_.joinable()) {
        scanThread_.join();
    }
}

void RcpCameraManager::startWifiScan() {
    if (stopRequested_.load(std::memory_order_acquire)) {
        return;
    }
    if (scanInProgress_.exchange(true, std::memory_order_acq_rel)) {
        return;
    }

    {
        std::lock_guard<std::mutex> lock(dataMutex_);
        wifiScanStatus_ = "Scan Wi-Fi Windows en cours (WlanScan)...";
    }

    std::lock_guard<std::mutex> scanLock(scanThreadMutex_);
    if (scanThread_.joinable()) {
        scanThread_.join();
    }

    scanThread_ = std::thread([this]() {
        const auto scanRes = network::WindowsWifiSwitcher::scanAvailableNetworks();
        {
            std::lock_guard<std::mutex> lock(dataMutex_);
            wifiScanStatus_ = scanRes.statusMessage;
            if (scanRes.ok) {
                scannedNetworks_ = scanRes.networks;
            }
        }
        if (controller_ != nullptr) {
            controller_->logExternal("[RCP Wi-Fi] " + scanRes.statusMessage);
        }
        scanInProgress_.store(false, std::memory_order_release);
    });
}

bool RcpCameraManager::saveConfig() {
    std::array<RcpCameraSlot, kMaxRcpCameras> slotsCopy;
    int activeCopy = -1;
    {
        std::lock_guard<std::mutex> lock(dataMutex_);
        slotsCopy = slots_;
        activeCopy = activeSlot_;
    }
    return saveConfigToFile(configPath_, slotsCopy, activeCopy);
}

bool RcpCameraManager::loadConfig() {
    std::array<RcpCameraSlot, kMaxRcpCameras> loaded;
    int lastActive = -1;
    const bool ok = loadConfigFromFile(configPath_, loaded, &lastActive);
    {
        std::lock_guard<std::mutex> lock(dataMutex_);
        slots_ = loaded;
        for (int i = 0; i < kMaxRcpCameras; ++i) {
            const size_t idx = static_cast<size_t>(i);
            if (i != activeSlot_ && i != switchingSlot_) {
                runtime_[idx].state = slots_[idx].ssid.empty()
                    ? RcpSlotState::Unconfigured
                    : RcpSlotState::Offline;
                runtime_[idx].detail = slots_[idx].ssid.empty()
                    ? "SSID non configure"
                    : ("Hors ligne (" + slots_[idx].ssid + ")");
            }
        }
    }
    return ok;
}

void RcpCameraManager::updateSlots(const std::array<RcpCameraSlot, kMaxRcpCameras>& updatedSlots) {
    {
        std::lock_guard<std::mutex> lock(dataMutex_);
        for (int i = 0; i < kMaxRcpCameras; ++i) {
            const size_t idx = static_cast<size_t>(i);
            slots_[idx] = updatedSlots[idx];
            slots_[idx].slotNumber = i + 1;
            if (slots_[idx].customName.empty()) {
                slots_[idx].customName = "CAM " + std::to_string(i + 1);
            }
            if (slots_[idx].ipAddress.empty()) {
                slots_[idx].ipAddress = "192.168.122.1";
            }
            slots_[idx].port = std::clamp(slots_[idx].port, 1, 65535);

            if (i != activeSlot_ && i != switchingSlot_) {
                runtime_[idx].state = slots_[idx].ssid.empty()
                    ? RcpSlotState::Unconfigured
                    : RcpSlotState::Offline;
                runtime_[idx].detail = slots_[idx].ssid.empty()
                    ? "SSID non configure"
                    : ("Pret (" + slots_[idx].ssid + ")");
            }
        }
        statusBanner_ = "Configuration 6 cameras sauvegardee.";
    }
    saveConfig();
}

void RcpCameraManager::switchToSlot(int slotIndex, bool autoSimFallback) {
    if (slotIndex < 0 || slotIndex >= kMaxRcpCameras) {
        return;
    }

    const uint64_t newGen = switchGeneration_.fetch_add(1, std::memory_order_acq_rel) + 1;
    (void)newGen;

    {
        std::lock_guard<std::mutex> lock(dataMutex_);
        const size_t idx = static_cast<size_t>(slotIndex);
        for (int i = 0; i < kMaxRcpCameras; ++i) {
            const size_t j = static_cast<size_t>(i);
            if (i == slotIndex) {
                runtime_[j].state = RcpSlotState::Connecting;
                runtime_[j].detail = "Connexion en cours...";
            } else if (i == activeSlot_) {
                runtime_[j].state = slots_[j].ssid.empty()
                    ? RcpSlotState::Unconfigured
                    : RcpSlotState::Offline;
                runtime_[j].detail = "Hors ligne";
            }
        }
        switchingSlot_ = slotIndex;
        isSwitching_ = true;
        statusBanner_ = "Basculement vers " + slots_[idx].customName + "...";
    }

    {
        std::lock_guard<std::mutex> lock(workerMutex_);
        pendingSlotIndex_ = slotIndex;
        pendingAutoSimFallback_ = autoSimFallback;
        hasPendingSwitch_ = true;
    }
    workerCv_.notify_one();
}

RcpStatusSnapshot RcpCameraManager::getSnapshot() const {
    RcpStatusSnapshot snap;
    snap.isScanningWifi = scanInProgress_.load(std::memory_order_acquire);
    {
        std::lock_guard<std::mutex> lock(dataMutex_);
        snap.activeSlot = activeSlot_;
        snap.switchingSlot = switchingSlot_;
        snap.isSwitching = isSwitching_;
        snap.statusBanner = statusBanner_;
        snap.configFilePath = configPath_.string();
        snap.wifiScanStatus = wifiScanStatus_;
        snap.scannedNetworks = scannedNetworks_;
        snap.slots = slots_;
        snap.runtime = runtime_;
    }

    // Reflete l'etat en temps reel de la camera active depuis SonyWifiController
    if (controller_ != nullptr && !snap.isSwitching &&
        snap.activeSlot >= 0 && snap.activeSlot < kMaxRcpCameras) {
        const auto camState = controller_->getSnapshot();
        const size_t idx = static_cast<size_t>(snap.activeSlot);
        switch (camState.connectionState) {
            case sony::ConnectionState::Connected:
                snap.runtime[idx].state = RcpSlotState::Active;
                snap.runtime[idx].detail = "Active (" + camState.cameraIp + ")";
                break;
            case sony::ConnectionState::Simulated:
                snap.runtime[idx].state = RcpSlotState::Active;
                snap.runtime[idx].detail = "Active (Simulation)";
                break;
            case sony::ConnectionState::Connecting:
                snap.runtime[idx].state = RcpSlotState::Connecting;
                snap.runtime[idx].detail = "Connexion Sony API...";
                break;
            case sony::ConnectionState::Disconnected:
                snap.runtime[idx].state = RcpSlotState::Offline;
                snap.runtime[idx].detail = "Hors ligne";
                break;
        }
    }

    return snap;
}

void RcpCameraManager::setSlotRuntime(int slotIndex, RcpSlotState st, const std::string& detail) {
    if (slotIndex < 0 || slotIndex >= kMaxRcpCameras) {
        return;
    }
    std::lock_guard<std::mutex> lock(dataMutex_);
    runtime_[static_cast<size_t>(slotIndex)].state = st;
    runtime_[static_cast<size_t>(slotIndex)].detail = detail;
}

void RcpCameraManager::setBanner(const std::string& banner) {
    std::lock_guard<std::mutex> lock(dataMutex_);
    statusBanner_ = banner;
}

void RcpCameraManager::workerLoop() {
    while (true) {
        int slotIndex = -1;
        bool autoSim = true;
        uint64_t myGen = 0;

        {
            std::unique_lock<std::mutex> lock(workerMutex_);
            workerCv_.wait(lock, [this]() {
                return stopRequested_.load(std::memory_order_acquire) || hasPendingSwitch_;
            });
            if (stopRequested_.load(std::memory_order_acquire)) {
                break;
            }
            slotIndex = pendingSlotIndex_;
            autoSim = pendingAutoSimFallback_;
            hasPendingSwitch_ = false;
            myGen = switchGeneration_.load(std::memory_order_acquire);
        }

        executeSwitch(slotIndex, autoSim, myGen);
    }
}

void RcpCameraManager::executeSwitch(int slotIndex, bool autoSimFallback, uint64_t generation) {
    if (controller_ == nullptr || slotIndex < 0 || slotIndex >= kMaxRcpCameras) {
        return;
    }

    auto isCancelled = [this, generation]() -> bool {
        return stopRequested_.load(std::memory_order_acquire) ||
               switchGeneration_.load(std::memory_order_acquire) != generation;
    };

    RcpCameraSlot slot;
    {
        std::lock_guard<std::mutex> lock(dataMutex_);
        slot = slots_[static_cast<size_t>(slotIndex)];
    }

    // 1. Deconnexion propre de la session JSON-RPC & Liveview en cours
    setSlotRuntime(slotIndex, RcpSlotState::Connecting, "Arret session en cours...");
    setBanner(slot.customName + " : deconnexion camera precedente...");
    controller_->logExternal("[RCP] Basculement vers " + slot.customName + " -> arret session precedente.");
    controller_->disconnect();

    if (isCancelled()) {
        return;
    }

    // 2. Basculement Wi-Fi Windows natif via wlanapi.lib (sans toucher l'Ethernet)
    if (!slot.ssid.empty()) {
        setSlotRuntime(slotIndex, RcpSlotState::Connecting, "Wi-Fi -> " + slot.ssid);
        setBanner(slot.customName + " : connexion Wi-Fi " + slot.ssid + "...");

        const auto wifiRes = network::WindowsWifiSwitcher::connectAndWaitForCamera(
            slot.ssid,
            slot.password,
            slot.ipAddress,
            slot.port,
            isCancelled,
            [this, slotIndex, &slot](const std::string& msg) {
                setSlotRuntime(slotIndex, RcpSlotState::Connecting, msg);
                setBanner(slot.customName + " : " + msg);
                controller_->logExternal("[RCP Wi-Fi] " + msg);
            }
        );

        if (isCancelled()) {
            return;
        }

        if (!wifiRes.ok) {
            controller_->logExternal("[RCP Wi-Fi] Echec : " + wifiRes.statusMessage);
            if (!autoSimFallback) {
                setSlotRuntime(slotIndex, RcpSlotState::Error, wifiRes.statusMessage);
                {
                    std::lock_guard<std::mutex> lock(dataMutex_);
                    isSwitching_ = false;
                    switchingSlot_ = -1;
                    activeSlot_ = slotIndex;
                    statusBanner_ = slot.customName + " : " + wifiRes.statusMessage;
                }
                return;
            }
        }
    } else {
        controller_->logExternal("[RCP] " + slot.customName + " : aucun SSID configure, connexion IP directe " + slot.ipAddress);
    }

    if (isCancelled()) {
        return;
    }

    // 3. Relance decouverte SSDP, listes Diaph/ISO/Shutter et flux Liveview
    setSlotRuntime(slotIndex, RcpSlotState::Connecting, "SSDP + API Sony a7R III...");
    setBanner(slot.customName + " : decouverte SSDP & Liveview...");
    controller_->connectAsync(slot.ipAddress, slot.port, autoSimFallback, true);

    // 4. Attend la fin de connectWorker (max 10s) pour mettre a jour le voyant Active/Offline
    const auto apiDeadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
    while (std::chrono::steady_clock::now() < apiDeadline) {
        if (isCancelled()) {
            return;
        }
        const auto snap = controller_->getSnapshot();
        if (snap.connectionState == sony::ConnectionState::Connected) {
            setSlotRuntime(slotIndex, RcpSlotState::Active, "Active (" + snap.cameraIp + ")");
            {
                std::lock_guard<std::mutex> lock(dataMutex_);
                activeSlot_ = slotIndex;
                switchingSlot_ = -1;
                isSwitching_ = false;
                statusBanner_ = slot.customName + " ACTIVE (" + snap.cameraIp + ")";
            }
            saveConfig();
            return;
        }
        if (snap.connectionState == sony::ConnectionState::Simulated) {
            setSlotRuntime(slotIndex, RcpSlotState::Active, "Active (Simulation)");
            {
                std::lock_guard<std::mutex> lock(dataMutex_);
                activeSlot_ = slotIndex;
                switchingSlot_ = -1;
                isSwitching_ = false;
                statusBanner_ = slot.customName + " ACTIVE (Mode Simulation)";
            }
            saveConfig();
            return;
        }
        if (snap.connectionState == sony::ConnectionState::Disconnected) {
            setSlotRuntime(slotIndex, RcpSlotState::Offline, "Hors ligne");
            {
                std::lock_guard<std::mutex> lock(dataMutex_);
                activeSlot_ = slotIndex;
                switchingSlot_ = -1;
                isSwitching_ = false;
                statusBanner_ = slot.customName + " hors ligne";
            }
            return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(150));
    }

    std::lock_guard<std::mutex> lock(dataMutex_);
    activeSlot_ = slotIndex;
    switchingSlot_ = -1;
    isSwitching_ = false;
    statusBanner_ = slot.customName + " : connexion initialisee";
}

} // namespace rcp
