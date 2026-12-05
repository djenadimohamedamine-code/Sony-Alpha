#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <vector>

namespace sony {

enum class BleConnectionState {
    Disconnected,
    Scanning,
    Connecting,
    Connected,
    Unavailable
};

struct BleDiscoveredDevice {
    uint64_t address = 0;
    std::string addressText;
    std::string name;
    int rssi = 0;
    bool isPaired = false;
};

/**
 * @brief Controleur Bluetooth BLE natif Windows (C++/WinRT) implementant le protocole
 *        Sony RMT-P1BT pour piloter le Clear Image Zoom sur ILCE-7RM3.
 *
 * - Service UUID       : 8000FF00-FF00-FFFF-FFFF-FFFFFFFFFFFF
 * - Write Char UUID    : 0000FF01-0000-1000-8000-00805F9B34FB (WriteWithResponse)
 * - Zoom + (Push-In)   : 02 45 XX (XX = 0x10..0x7F) | 02 44 00 (stop)
 * - Zoom - (Pull-Out)  : 02 47 XX (XX = 0x10..0x7F) | 02 46 00 (stop)
 */
class SonyBleController {
public:
    using StateCallback = std::function<void(
        BleConnectionState state,
        const std::string& statusText,
        const std::string& deviceName,
        const std::vector<BleDiscoveredDevice>& devices
    )>;
    using LogCallback = std::function<void(const std::string& message)>;

    SonyBleController();
    ~SonyBleController();

    SonyBleController(const SonyBleController&) = delete;
    SonyBleController& operator=(const SonyBleController&) = delete;

    void setStateCallback(StateCallback cb);
    void setLogCallback(LogCallback cb);

    bool isConnected() const noexcept;

    void startScan();
    void connectToDevice(uint64_t bluetoothAddress);
    void disconnect();

    bool sendZoomStart(bool zoomIn, uint8_t speed);
    bool sendZoomStop(bool zoomIn);
    bool sendZoomOneShot(bool zoomIn, uint8_t speed, int pulseMs = 150);

    static uint8_t clampSpeed(uint8_t speed) noexcept;
    static std::string formatBluetoothAddress(uint64_t address);

private:
    struct Impl;

    void workerLoop();
    void enqueueTask(std::function<void()> task);
    void publishState(BleConnectionState state, const std::string& statusText, const std::string& deviceName);
    void emitLog(const std::string& msg);

    void scanInternal();
    void connectInternal(uint64_t bluetoothAddress);
    void disconnectInternal(bool logDisconnect);
    void stopScanInternal();
    bool writeBytesInternal(const std::vector<uint8_t>& bytes);

    std::unique_ptr<Impl> impl_;

    mutable std::mutex callbackMutex_;
    StateCallback onStateChanged_;
    LogCallback onLog_;

    mutable std::mutex stateMutex_;
    BleConnectionState currentState_ = BleConnectionState::Disconnected;
    std::string currentStatusText_ = "BLE deconnecte";
    std::string currentDeviceName_;
    std::vector<BleDiscoveredDevice> discoveredDevices_;
    bool scanActive_ = false;
    bool autoConnectQueued_ = false;
    std::chrono::steady_clock::time_point scanDeadline_{};
    std::atomic<bool> connected_{false};

    std::mutex queueMutex_;
    std::condition_variable queueCv_;
    std::queue<std::function<void()>> taskQueue_;
    std::atomic<bool> stopWorker_{false};
    std::thread workerThread_;
};

} // namespace sony
