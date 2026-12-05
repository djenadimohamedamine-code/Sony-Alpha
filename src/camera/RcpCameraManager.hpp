#pragma once

#include "camera/SonyWifiController.hpp"
#include "network/WindowsWifiSwitcher.hpp"

#include <array>
#include <atomic>
#include <condition_variable>
#include <filesystem>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace rcp {

constexpr int kMaxRcpCameras = 6;

enum class RcpSlotState {
    Unconfigured,
    Offline,
    Connecting,
    Active,
    Error
};

struct RcpCameraSlot {
    int slotNumber = 1;                  // 1..6
    std::string customName = "CAM 1";    // Nom affiche sur le bouton RCP
    std::string ssid;                    // Ex: DIRECT-xxxx:ILCE-7RM3
    std::string password;                // Mot de passe Wi-Fi Sony
    std::string ipAddress = "192.168.122.1";
    int port = 8080;
};

struct RcpSlotRuntimeStatus {
    RcpSlotState state = RcpSlotState::Offline;
    std::string detail = "Pret";
};

struct RcpStatusSnapshot {
    int activeSlot = -1;                 // 0..5 ou -1 si aucune
    int switchingSlot = -1;              // 0..5 pendant un switch ou -1
    bool isSwitching = false;
    std::string statusBanner = "Mode RCP pret (configurez CAM 1..6)";
    std::string configFilePath;
    bool isScanningWifi = false;
    std::string wifiScanStatus = "Cliquez sur Scanner Wi-Fi pour lister les reseaux DIRECT-* disponibles.";
    std::vector<network::ScannedWifiNetwork> scannedNetworks;
    std::array<RcpCameraSlot, kMaxRcpCameras> slots;
    std::array<RcpSlotRuntimeStatus, kMaxRcpCameras> runtime;
};

/**
 * @brief Gestionnaire RCP 6 cameras avec persistance cameras_config.json
 *        et basculement Wi-Fi Windows automatique dans un thread dedie.
 */
class RcpCameraManager {
public:
    explicit RcpCameraManager(sony::SonyWifiController* controller);
    ~RcpCameraManager();

    RcpCameraManager(const RcpCameraManager&) = delete;
    RcpCameraManager& operator=(const RcpCameraManager&) = delete;

    void shutdown();

    static std::filesystem::path defaultConfigPath();
    static std::array<RcpCameraSlot, kMaxRcpCameras> makeDefaultSlots();
    static bool saveConfigToFile(
        const std::filesystem::path& filePath,
        const std::array<RcpCameraSlot, kMaxRcpCameras>& slots,
        int lastActiveSlot = -1
    );
    static bool loadConfigFromFile(
        const std::filesystem::path& filePath,
        std::array<RcpCameraSlot, kMaxRcpCameras>& outSlots,
        int* outLastActiveSlot = nullptr
    );

    bool saveConfig();
    bool loadConfig();

    void updateSlots(const std::array<RcpCameraSlot, kMaxRcpCameras>& updatedSlots);

    /**
     * @brief Declenche le basculement asynchrone vers CAM (index 0..5) sans bloquer l'UI.
     */
    void switchToSlot(int slotIndex, bool autoSimFallback);

    /**
     * @brief Declenche un scan Wi-Fi Windows asynchrone (WlanScan + WlanGetAvailableNetworkList).
     */
    void startWifiScan();

    /**
     * @brief Retourne l'etat complet pour l'interface ImGui (synchronise avec SonyWifiController).
     */
    RcpStatusSnapshot getSnapshot() const;

private:
    void workerLoop();
    void executeSwitch(int slotIndex, bool autoSimFallback, uint64_t generation);
    void setSlotRuntime(int slotIndex, RcpSlotState st, const std::string& detail);
    void setBanner(const std::string& banner);

    sony::SonyWifiController* controller_ = nullptr;
    std::filesystem::path configPath_;

    mutable std::mutex dataMutex_;
    std::array<RcpCameraSlot, kMaxRcpCameras> slots_;
    std::array<RcpSlotRuntimeStatus, kMaxRcpCameras> runtime_;
    int activeSlot_ = -1;
    int switchingSlot_ = -1;
    bool isSwitching_ = false;
    std::string statusBanner_ = "Mode RCP pret (CAM 1..6)";
    std::string wifiScanStatus_ = "Cliquez sur Scanner Wi-Fi pour lister les reseaux DIRECT-* disponibles.";
    std::vector<network::ScannedWifiNetwork> scannedNetworks_;

    std::mutex scanThreadMutex_;
    std::thread scanThread_;
    std::atomic<bool> scanInProgress_{false};

    std::mutex workerMutex_;
    std::condition_variable workerCv_;
    std::thread workerThread_;
    std::atomic<bool> stopRequested_{false};
    bool hasPendingSwitch_ = false;
    int pendingSlotIndex_ = -1;
    bool pendingAutoSimFallback_ = true;
    std::atomic<uint64_t> switchGeneration_{0};
};

} // namespace rcp
