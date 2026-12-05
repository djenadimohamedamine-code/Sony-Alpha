#include "camera/SonyBleController.hpp"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <iomanip>
#include <sstream>

#if defined(_WIN32) && defined(_MSC_VER)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#pragma warning(push, 0)
#include <windows.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Devices.Bluetooth.h>
#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h>
#include <winrt/Windows.Devices.Enumeration.h>
#include <winrt/Windows.Devices.Radios.h>
#include <winrt/Windows.Storage.Streams.h>
#pragma warning(pop)
#endif

namespace sony {

namespace {

bool containsCaseInsensitive(const std::string& haystack, const char* needle) {
    std::string lowerHaystack = haystack;
    std::transform(lowerHaystack.begin(), lowerHaystack.end(), lowerHaystack.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    std::string lowerNeedle(needle);
    std::transform(lowerNeedle.begin(), lowerNeedle.end(), lowerNeedle.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    return lowerHaystack.find(lowerNeedle) != std::string::npos;
}

bool isSonyCameraName(const std::string& name) {
    return containsCaseInsensitive(name, "ILCE") ||
           containsCaseInsensitive(name, "RN7M3") ||
           containsCaseInsensitive(name, "Sony") ||
           containsCaseInsensitive(name, "a7R") ||
           containsCaseInsensitive(name, "ZV-") ||
           containsCaseInsensitive(name, "DSC-");
}

std::string formatHexBytes(const std::vector<uint8_t>& bytes) {
    std::ostringstream oss;
    oss << std::uppercase << std::hex << std::setfill('0');
    for (size_t i = 0; i < bytes.size(); ++i) {
        if (i > 0) oss << ' ';
        oss << std::setw(2) << static_cast<unsigned int>(bytes[i]);
    }
    return oss.str();
}

#if defined(_WIN32) && defined(_MSC_VER)
constexpr winrt::guid kSonyServiceGuid{
    0x8000FF00, 0xFF00, 0xFFFF, {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF}
};
constexpr winrt::guid kSonyWriteCharGuid{
    0x0000FF01, 0x0000, 0x1000, {0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB}
};
constexpr winrt::guid kSonyNotifyCharGuid{
    0x0000FF02, 0x0000, 0x1000, {0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB}
};
#endif

} // namespace

struct SonyBleController::Impl {
#if defined(_WIN32) && defined(_MSC_VER)
    winrt::Windows::Devices::Bluetooth::Advertisement::BluetoothLEAdvertisementWatcher watcher{nullptr};
    winrt::event_token watcherReceivedToken{};

    winrt::Windows::Devices::Bluetooth::BluetoothLEDevice device{nullptr};
    winrt::event_token connStatusToken{};
    winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::GattDeviceService service{nullptr};
    winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::GattCharacteristic writeChar{nullptr};
    winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::GattCharacteristic notifyChar{nullptr};
    uint64_t activeAddress = 0;

    void clearWatcher() {
        if (watcher != nullptr) {
            try {
                if (watcherReceivedToken) {
                    watcher.Received(watcherReceivedToken);
                    watcherReceivedToken = {};
                }
                watcher.Stop();
            } catch (...) {
            }
            watcher = nullptr;
        }
    }

    void clearConnection() {
        if (device != nullptr && connStatusToken) {
            try {
                device.ConnectionStatusChanged(connStatusToken);
            } catch (...) {
            }
            connStatusToken = {};
        }
        writeChar = nullptr;
        notifyChar = nullptr;
        if (service != nullptr) {
            try {
                service.Close();
            } catch (...) {
            }
            service = nullptr;
        }
        if (device != nullptr) {
            try {
                device.Close();
            } catch (...) {
            }
            device = nullptr;
        }
        activeAddress = 0;
    }
#endif
};

SonyBleController::SonyBleController() : impl_(std::make_unique<Impl>()) {
    workerThread_ = std::thread(&SonyBleController::workerLoop, this);
}

SonyBleController::~SonyBleController() {
    {
        std::lock_guard<std::mutex> lock(queueMutex_);
        stopWorker_.store(true, std::memory_order_release);
    }
    queueCv_.notify_all();
    if (workerThread_.joinable()) {
        workerThread_.join();
    }
}

void SonyBleController::setStateCallback(StateCallback cb) {
    std::lock_guard<std::mutex> lock(callbackMutex_);
    onStateChanged_ = std::move(cb);
}

void SonyBleController::setLogCallback(LogCallback cb) {
    std::lock_guard<std::mutex> lock(callbackMutex_);
    onLog_ = std::move(cb);
}

bool SonyBleController::isConnected() const noexcept {
    return connected_.load(std::memory_order_acquire);
}

uint8_t SonyBleController::clampSpeed(uint8_t speed) noexcept {
    return std::clamp<uint8_t>(speed, uint8_t{0x10}, uint8_t{0x7F});
}

std::string SonyBleController::formatBluetoothAddress(uint64_t address) {
    char buf[24]{};
    std::snprintf(
        buf,
        sizeof(buf),
        "%02X:%02X:%02X:%02X:%02X:%02X",
        static_cast<unsigned int>((address >> 40) & 0xFF),
        static_cast<unsigned int>((address >> 32) & 0xFF),
        static_cast<unsigned int>((address >> 24) & 0xFF),
        static_cast<unsigned int>((address >> 16) & 0xFF),
        static_cast<unsigned int>((address >> 8) & 0xFF),
        static_cast<unsigned int>(address & 0xFF)
    );
    return std::string(buf);
}

void SonyBleController::startScan() {
    enqueueTask([this]() { scanInternal(); });
}

void SonyBleController::connectToDevice(uint64_t bluetoothAddress) {
    enqueueTask([this, bluetoothAddress]() { connectInternal(bluetoothAddress); });
}

void SonyBleController::disconnect() {
    enqueueTask([this]() { disconnectInternal(true); });
}

bool SonyBleController::sendZoomStart(bool zoomIn, uint8_t speed) {
    if (!isConnected()) {
        return false;
    }
    const uint8_t clamped = clampSpeed(speed);
    const uint8_t opcode = zoomIn ? 0x45 : 0x47;
    const std::vector<uint8_t> cmd{0x02, opcode, clamped};
    enqueueTask([this, cmd]() { (void)writeBytesInternal(cmd); });
    return true;
}

bool SonyBleController::sendZoomStop(bool zoomIn) {
    if (!isConnected()) {
        return false;
    }
    const uint8_t opcode = zoomIn ? 0x44 : 0x46;
    const std::vector<uint8_t> cmd{0x02, opcode, 0x00};
    enqueueTask([this, cmd]() { (void)writeBytesInternal(cmd); });
    return true;
}

bool SonyBleController::sendZoomOneShot(bool zoomIn, uint8_t speed, int pulseMs) {
    if (!isConnected()) {
        return false;
    }
    const uint8_t clamped = clampSpeed(speed);
    const uint8_t startOp = zoomIn ? 0x45 : 0x47;
    const uint8_t stopOp = zoomIn ? 0x44 : 0x46;
    const int clampedMs = std::clamp(pulseMs, 40, 600);
    enqueueTask([this, startOp, stopOp, clamped, clampedMs]() {
        if (writeBytesInternal({0x02, startOp, clamped})) {
            std::this_thread::sleep_for(std::chrono::milliseconds(clampedMs));
            (void)writeBytesInternal({0x02, stopOp, 0x00});
        }
    });
    return true;
}

void SonyBleController::enqueueTask(std::function<void()> task) {
    {
        std::lock_guard<std::mutex> lock(queueMutex_);
        if (stopWorker_.load(std::memory_order_acquire)) {
            return;
        }
        taskQueue_.push(std::move(task));
    }
    queueCv_.notify_one();
}

void SonyBleController::publishState(
    BleConnectionState state,
    const std::string& statusText,
    const std::string& deviceName
) {
    std::vector<BleDiscoveredDevice> snapshotDevices;
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        currentState_ = state;
        currentStatusText_ = statusText;
        currentDeviceName_ = deviceName;
        snapshotDevices = discoveredDevices_;
    }

    StateCallback cb;
    {
        std::lock_guard<std::mutex> lock(callbackMutex_);
        cb = onStateChanged_;
    }
    if (cb) {
        cb(state, statusText, deviceName, snapshotDevices);
    }
}

void SonyBleController::emitLog(const std::string& msg) {
    LogCallback cb;
    {
        std::lock_guard<std::mutex> lock(callbackMutex_);
        cb = onLog_;
    }
    if (cb) {
        cb(msg);
    }
}

void SonyBleController::workerLoop() {
#if defined(_WIN32) && defined(_MSC_VER)
    bool apartmentInitialized = false;
    try {
        winrt::init_apartment(winrt::apartment_type::multi_threaded);
        apartmentInitialized = true;
    } catch (...) {
    }
#endif

    while (true) {
        std::function<void()> task;
        bool scanTimedOut = false;

        {
            std::unique_lock<std::mutex> lock(queueMutex_);
            while (taskQueue_.empty() && !stopWorker_.load(std::memory_order_acquire)) {
                bool isScanning = false;
                std::chrono::steady_clock::time_point deadline{};
                {
                    std::lock_guard<std::mutex> sLock(stateMutex_);
                    isScanning = scanActive_;
                    deadline = scanDeadline_;
                }

                if (isScanning) {
                    if (std::chrono::steady_clock::now() >= deadline) {
                        scanTimedOut = true;
                        break;
                    }
                    queueCv_.wait_until(lock, deadline);
                } else {
                    queueCv_.wait(lock);
                }
            }

            if (stopWorker_.load(std::memory_order_acquire) && taskQueue_.empty()) {
                break;
            }
            if (!taskQueue_.empty()) {
                task = std::move(taskQueue_.front());
                taskQueue_.pop();
            }
        }

        if (task) {
            task();
        } else if (scanTimedOut) {
            stopScanInternal();
            bool wasScanning = false;
            size_t count = 0;
            {
                std::lock_guard<std::mutex> sLock(stateMutex_);
                wasScanning = (currentState_ == BleConnectionState::Scanning);
                count = discoveredDevices_.size();
            }
            if (wasScanning) {
                const std::string msg = count > 0
                    ? ("Scan BLE termine (" + std::to_string(count) + " appareil(s) trouve(s))")
                    : "Aucune Sony ILCE-7RM3 detectee en BLE";
                publishState(BleConnectionState::Disconnected, msg, "");
                emitLog("BLE : " + msg + ". Verifiez Menu > Reseau > Fonct. Ctrl Bluetooth = ON.");
            }
        }
    }

    stopScanInternal();
    disconnectInternal(false);

#if defined(_WIN32) && defined(_MSC_VER)
    if (apartmentInitialized) {
        winrt::uninit_apartment();
    }
#endif
}

void SonyBleController::stopScanInternal() {
    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        scanActive_ = false;
    }
#if defined(_WIN32) && defined(_MSC_VER)
    impl_->clearWatcher();
#endif
}

void SonyBleController::scanInternal() {
#if !defined(_WIN32) || !defined(_MSC_VER)
    publishState(BleConnectionState::Unavailable, "BLE WinRT disponible uniquement sous Windows MSVC", "");
    emitLog("BLE : support Bluetooth LE natif actif uniquement sur build Windows MSVC.");
    return;
#else
    using namespace winrt::Windows::Devices::Bluetooth;
    using namespace winrt::Windows::Devices::Bluetooth::Advertisement;
    using namespace winrt::Windows::Devices::Enumeration;
    using namespace winrt::Windows::Devices::Radios;

    stopScanInternal();
    disconnectInternal(false);

    {
        std::lock_guard<std::mutex> lock(stateMutex_);
        discoveredDevices_.clear();
        autoConnectQueued_ = false;
    }

    try {
        auto adapter = BluetoothAdapter::GetDefaultAsync().get();
        if (adapter == nullptr) {
            publishState(BleConnectionState::Unavailable, "Adaptateur Bluetooth introuvable", "");
            emitLog("BLE : aucun adaptateur Bluetooth detecte sur ce PC.");
            return;
        }
        if (!adapter.IsLowEnergySupported()) {
            publishState(BleConnectionState::Unavailable, "Bluetooth Low Energy non supporte", "");
            emitLog("BLE : cet adaptateur ne supporte pas Bluetooth LE.");
            return;
        }

        auto radio = adapter.GetRadioAsync().get();
        if (radio != nullptr && radio.State() != RadioState::On) {
            publishState(BleConnectionState::Unavailable, "Bluetooth desactive sur Windows", "");
            emitLog("BLE : activez le Bluetooth dans Parametres Windows.");
            return;
        }
    } catch (const winrt::hresult_error& ex) {
        emitLog("BLE avertissement adaptateur : " + winrt::to_string(ex.message()));
    }

    // 1. Verifie les boitiers Sony deja jumeles dans Windows
    try {
        const auto selector = BluetoothLEDevice::GetDeviceSelectorFromPairingState(true);
        const auto pairedInfos = DeviceInformation::FindAllAsync(selector).get();
        uint64_t connectedPairedAddr = 0;

        for (const auto& info : pairedInfos) {
            try {
                auto dev = BluetoothLEDevice::FromIdAsync(info.Id()).get();
                if (dev == nullptr) continue;

                const std::string devName = winrt::to_string(dev.Name());
                const uint64_t addr = dev.BluetoothAddress();
                const bool isConn = (dev.ConnectionStatus() == BluetoothConnectionStatus::Connected);

                if (isSonyCameraName(devName) || isConn) {
                    BleDiscoveredDevice entry;
                    entry.address = addr;
                    entry.addressText = formatBluetoothAddress(addr);
                    entry.name = devName.empty() ? ("Sony (" + entry.addressText + ")") : devName;
                    entry.rssi = 0;
                    entry.isPaired = true;

                    {
                        std::lock_guard<std::mutex> lock(stateMutex_);
                        discoveredDevices_.push_back(entry);
                    }
                    emitLog("BLE jumele trouve : " + entry.name + " [" + entry.addressText + "]");

                    if (isConn && isSonyCameraName(devName) && connectedPairedAddr == 0) {
                        connectedPairedAddr = addr;
                    }
                }
                dev.Close();
            } catch (...) {
            }
        }

        if (connectedPairedAddr != 0) {
            emitLog("BLE : boitier deja connecte a Windows -> ouverture GATT...");
            connectInternal(connectedPairedAddr);
            return;
        }
    } catch (const winrt::hresult_error& ex) {
        emitLog("BLE lecture appareils jumeles : " + winrt::to_string(ex.message()));
    }

    // 2. Lance le scan actif des annonces BLE
    try {
        BluetoothLEAdvertisementWatcher watcher;
        watcher.ScanningMode(BluetoothLEScanningMode::Active);

        impl_->watcherReceivedToken = watcher.Received(
            [this](const BluetoothLEAdvertisementWatcher&, const BluetoothLEAdvertisementReceivedEventArgs& args) {
                const uint64_t addr = args.BluetoothAddress();
                const int rssi = static_cast<int>(args.RawSignalStrengthInDBm());
                const auto adv = args.Advertisement();
                const std::string advName = winrt::to_string(adv.LocalName());

                bool hasSonyService = false;
                for (const auto& uuid : adv.ServiceUuids()) {
                    if (uuid == kSonyServiceGuid) {
                        hasSonyService = true;
                        break;
                    }
                }

                bool hasSonyMfg = false;
                for (const auto& mfg : adv.ManufacturerData()) {
                    if (mfg.CompanyId() == 0x012D) {
                        hasSonyMfg = true;
                        break;
                    }
                }

                const bool hasSonyName = isSonyCameraName(advName);
                if (!hasSonyService && !hasSonyName && !hasSonyMfg) {
                    return;
                }

                const std::string addrTxt = formatBluetoothAddress(addr);
                const std::string displayName = advName.empty() ? ("Sony Camera (" + addrTxt + ")") : advName;

                bool shouldPublish = false;
                bool shouldAutoConnect = false;
                {
                    std::lock_guard<std::mutex> lock(stateMutex_);
                    auto it = std::find_if(discoveredDevices_.begin(), discoveredDevices_.end(), [addr](const BleDiscoveredDevice& d) {
                        return d.address == addr;
                    });
                    if (it == discoveredDevices_.end()) {
                        BleDiscoveredDevice entry;
                        entry.address = addr;
                        entry.addressText = addrTxt;
                        entry.name = displayName;
                        entry.rssi = rssi;
                        discoveredDevices_.push_back(entry);
                        shouldPublish = true;
                    } else {
                        if (!advName.empty() && it->name != advName) {
                            it->name = advName;
                            shouldPublish = true;
                        }
                        if (it->rssi != rssi) {
                            it->rssi = rssi;
                            shouldPublish = true;
                        }
                    }

                    std::sort(discoveredDevices_.begin(), discoveredDevices_.end(), [](const BleDiscoveredDevice& a, const BleDiscoveredDevice& b) {
                        return a.rssi > b.rssi;
                    });

                    if (currentState_ == BleConnectionState::Scanning &&
                        !autoConnectQueued_ &&
                        (containsCaseInsensitive(advName, "ILCE-7RM3") ||
                         containsCaseInsensitive(advName, "RN7M3") ||
                         hasSonyService ||
                         hasSonyName)) {
                        autoConnectQueued_ = true;
                        shouldAutoConnect = true;
                    }
                }

                if (shouldPublish) {
                    emitLog("BLE trouve : " + displayName + " [" + addrTxt + "] (RSSI " + std::to_string(rssi) + ")");
                    std::string statusCopy;
                    std::string devCopy;
                    BleConnectionState stCopy;
                    {
                        std::lock_guard<std::mutex> lock(stateMutex_);
                        stCopy = currentState_;
                        statusCopy = currentStatusText_;
                        devCopy = currentDeviceName_;
                    }
                    publishState(stCopy, statusCopy, devCopy);
                }

                if (shouldAutoConnect) {
                    enqueueTask([this, addr]() { connectInternal(addr); });
                }
            }
        );

        {
            std::lock_guard<std::mutex> lock(stateMutex_);
            scanActive_ = true;
            scanDeadline_ = std::chrono::steady_clock::now() + std::chrono::seconds(12);
        }

        impl_->watcher = watcher;
        publishState(BleConnectionState::Scanning, "Recherche BLE Sony a7R III...", "");
        emitLog("Scan BLE RMT-P1BT en cours (12 s)...");
        watcher.Start();
    } catch (const winrt::hresult_error& ex) {
        stopScanInternal();
        const std::string err = winrt::to_string(ex.message());
        publishState(BleConnectionState::Unavailable, "Erreur scan BLE", "");
        emitLog("BLE erreur demarrage scan : " + err);
    }
#endif
}

void SonyBleController::connectInternal(uint64_t bluetoothAddress) {
#if !defined(_WIN32) || !defined(_MSC_VER)
    (void)bluetoothAddress;
#else
    using namespace winrt::Windows::Devices::Bluetooth;
    using namespace winrt::Windows::Devices::Bluetooth::GenericAttributeProfile;
    using namespace winrt::Windows::Devices::Enumeration;

    stopScanInternal();
    disconnectInternal(false);

    const std::string addrTxt = formatBluetoothAddress(bluetoothAddress);
    publishState(BleConnectionState::Connecting, "Connexion BLE (" + addrTxt + ")...", addrTxt);
    emitLog("BLE : connexion GATT vers " + addrTxt + "...");

    try {
        auto device = BluetoothLEDevice::FromBluetoothAddressAsync(bluetoothAddress).get();
        if (device == nullptr) {
            publishState(BleConnectionState::Disconnected, "Echec connexion BLE", "");
            emitLog("BLE : impossible d'ouvrir " + addrTxt + ".");
            return;
        }

        std::string devName = winrt::to_string(device.Name());
        if (devName.empty()) {
            std::lock_guard<std::mutex> lock(stateMutex_);
            for (const auto& d : discoveredDevices_) {
                if (d.address == bluetoothAddress && !d.name.empty()) {
                    devName = d.name;
                    break;
                }
            }
        }
        if (devName.empty()) {
            devName = "Sony ILCE-7RM3";
        }

        impl_->device = device;
        impl_->activeAddress = bluetoothAddress;
        impl_->connStatusToken = device.ConnectionStatusChanged(
            [this, bluetoothAddress](const BluetoothLEDevice& sender, const winrt::Windows::Foundation::IInspectable&) {
                if (sender.ConnectionStatus() == BluetoothConnectionStatus::Disconnected) {
                    enqueueTask([this, bluetoothAddress]() {
                        if (impl_->activeAddress == bluetoothAddress) {
                            disconnectInternal(false);
                            publishState(BleConnectionState::Disconnected, "BLE deconnecte", "");
                            emitLog("BLE : liaison perdue avec la camera.");
                        }
                    });
                }
            }
        );

        publishState(BleConnectionState::Connecting, "Decouverte GATT (" + devName + ")...", devName);

        // Si Windows n'a pas encore finalise le jumelage chiffre, declenche le jumelage BLE
        // (ce qui fait apparaitre la confirmation sur l'ecran de la Sony a7R III).
        try {
            const auto devInfo = device.DeviceInformation();
            const auto pairing = devInfo.Pairing();
            if (!pairing.IsPaired() && pairing.CanPair()) {
                publishState(BleConnectionState::Connecting, "Jumelage BLE (" + devName + ")...", devName);
                emitLog("BLE : demande de jumelage -> validez OK sur l'ecran de la a7R III...");
                auto custom = pairing.Custom();
                auto reqToken = custom.PairingRequested(
                    [this](const DeviceInformationCustomPairing&, const DevicePairingRequestedEventArgs& args) {
                        emitLog("BLE : confirmation jumelage envoyee (appuyez sur OK sur la camera).");
                        args.Accept();
                    }
                );
                auto pairRes = custom.PairAsync(
                    DevicePairingKinds::ConfirmOnly,
                    DevicePairingProtectionLevel::Encryption
                ).get();
                if (pairRes.Status() != DevicePairingResultStatus::Paired &&
                    pairRes.Status() != DevicePairingResultStatus::AlreadyPaired) {
                    pairRes = custom.PairAsync(
                        DevicePairingKinds::ConfirmOnly,
                        DevicePairingProtectionLevel::Default
                    ).get();
                }
                custom.PairingRequested(reqToken);
                emitLog("BLE statut jumelage : " + std::to_string(static_cast<int>(pairRes.Status())));
            }
        } catch (const winrt::hresult_error& ex) {
            emitLog("BLE avertissement jumelage : " + winrt::to_string(ex.message()));
        }

        GattDeviceService sonyService{nullptr};
        auto svcResult = device.GetGattServicesForUuidAsync(kSonyServiceGuid, BluetoothCacheMode::Uncached).get();
        if (svcResult.Status() == GattCommunicationStatus::Success && svcResult.Services().Size() > 0) {
            sonyService = svcResult.Services().GetAt(0);
        } else {
            auto allRes = device.GetGattServicesAsync(BluetoothCacheMode::Uncached).get();
            if (allRes.Status() == GattCommunicationStatus::Success) {
                for (const auto& svc : allRes.Services()) {
                    if (svc.Uuid() == kSonyServiceGuid) {
                        sonyService = svc;
                    } else {
                        try {
                            svc.Close();
                        } catch (...) {
                        }
                    }
                }
            }
        }

        if (sonyService == nullptr) {
            impl_->clearConnection();
            publishState(BleConnectionState::Disconnected, "Service Sony BLE introuvable", "");
            emitLog("BLE : service 8000FF00 absent sur " + devName + " (jumelez la camera dans Windows).");
            return;
        }
        impl_->service = sonyService;

        auto charRes = sonyService.GetCharacteristicsForUuidAsync(kSonyWriteCharGuid, BluetoothCacheMode::Uncached).get();
        if (charRes.Status() != GattCommunicationStatus::Success || charRes.Characteristics().Size() == 0) {
            impl_->clearConnection();
            publishState(BleConnectionState::Disconnected, "Caracteristique FF01 absente", "");
            emitLog("BLE : caracteristique FF01 introuvable sur " + devName + ".");
            return;
        }
        impl_->writeChar = charRes.Characteristics().GetAt(0);

        try {
            auto notifyRes = sonyService.GetCharacteristicsForUuidAsync(kSonyNotifyCharGuid, BluetoothCacheMode::Uncached).get();
            if (notifyRes.Status() == GattCommunicationStatus::Success && notifyRes.Characteristics().Size() > 0) {
                auto nChar = notifyRes.Characteristics().GetAt(0);
                impl_->notifyChar = nChar;
                const uint32_t props = static_cast<uint32_t>(nChar.CharacteristicProperties());
                const uint32_t notifyMask = static_cast<uint32_t>(GattCharacteristicProperties::Notify);
                if ((props & notifyMask) != 0) {
                    (void)nChar.WriteClientCharacteristicConfigurationDescriptorAsync(
                        GattClientCharacteristicConfigurationDescriptorValue::Notify
                    ).get();
                }
            }
        } catch (...) {
        }

        connected_.store(true, std::memory_order_release);
        publishState(BleConnectionState::Connected, "BLE Connecte (" + devName + ")", devName);
        emitLog("BLE pret sur " + devName + " — FF01 (WriteWithResponse) actif.");
    } catch (const winrt::hresult_error& ex) {
        impl_->clearConnection();
        connected_.store(false, std::memory_order_release);
        const std::string err = winrt::to_string(ex.message());
        publishState(BleConnectionState::Disconnected, "Echec BLE", "");
        emitLog("BLE erreur connexion : " + err);
    }
#endif
}

void SonyBleController::disconnectInternal(bool logDisconnect) {
    stopScanInternal();
    connected_.store(false, std::memory_order_release);
#if defined(_WIN32) && defined(_MSC_VER)
    impl_->clearConnection();
#endif
    if (logDisconnect) {
        publishState(BleConnectionState::Disconnected, "BLE deconnecte", "");
        emitLog("BLE deconnecte.");
    }
}

bool SonyBleController::writeBytesInternal(const std::vector<uint8_t>& bytes) {
#if !defined(_WIN32) || !defined(_MSC_VER)
    (void)bytes;
    return false;
#else
    using namespace winrt::Windows::Devices::Bluetooth::GenericAttributeProfile;
    using namespace winrt::Windows::Storage::Streams;

    if (!isConnected() || impl_->writeChar == nullptr) {
        return false;
    }

    try {
        DataWriter writer;
        writer.WriteBytes(winrt::array_view<const uint8_t>(bytes.data(), bytes.data() + bytes.size()));
        const auto buffer = writer.DetachBuffer();
        const auto res = impl_->writeChar.WriteValueWithResultAsync(buffer, GattWriteOption::WriteWithResponse).get();
        if (res.Status() == GattCommunicationStatus::Success) {
            emitLog("BLE TX [" + formatHexBytes(bytes) + "]");
            return true;
        }
        emitLog(
            "BLE erreur ecriture FF01 (status " +
            std::to_string(static_cast<int>(res.Status())) +
            ") — verifiez appairage Bluetooth Windows / a7R III."
        );
        return false;
    } catch (const winrt::hresult_error& ex) {
        emitLog("BLE exception ecriture FF01 : " + winrt::to_string(ex.message()));
        return false;
    }
#endif
}

} // namespace sony
