#pragma once

#include "camera/LiveviewParser.hpp"
#include "camera/SonyBleController.hpp"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <mutex>
#include <optional>
#include <queue>
#include <string>
#include <thread>
#include <vector>

namespace sony {

enum class ConnectionState {
    Disconnected,
    Connecting,
    Connected,
    Simulated
};

enum class ZoomDirection {
    In,
    Out
};

enum class ZoomMovement {
    Start,
    Stop,
    OneShot
};

enum class TimedZoomMode {
    ContinuousSweep, // Envoie "start" puis "stop" apres la duree ou position cible
    PulseTrain       // Train d'impulsions programmees pour un travelling ultra-lent
};

struct TimedZoomRequest {
    ZoomDirection direction = ZoomDirection::In;
    TimedZoomMode mode = TimedZoomMode::ContinuousSweep;
    float durationSec = 5.0f;           // 1.0s a 10.0s
    bool useTargetPercent = false;      // Arrete aussi des que targetPercent est atteint
    float targetPercent = 100.0f;       // 0.0% (1.0x) a 100.0% (2.0x Clear Image Zoom)
    int pulseOnMs = 90;                 // Duree active d'une impulsion (mode PulseTrain)
    int pulseOffMs = 140;               // Pause entre impulsions (mode PulseTrain)
    uint8_t bleSpeed = 0x30;            // Vitesse zoom BLE RMT-P1BT (0x10..0x7F)
};

struct SsdpDiscoveryResult {
    std::string ipAddress;
    int port = 8080;
    std::string cameraServiceUrl;       // ex: http://192.168.122.1:8080/sony/camera
    std::string friendlyName;
};

struct CameraState {
    ConnectionState connectionState = ConnectionState::Disconnected;
    std::string statusText = "Non connecte";
    std::string cameraIp = "192.168.122.1";
    int cameraPort = 8080;
    std::string cameraEndpointUrl;
    std::string liveviewUrl;
    std::string cameraModel = "Sony ILCE-7RM3 (a7R III)";

    double latencyMs = 0.0;
    int batteryPercent = -1;
    std::string cameraStatus = "IDLE";
    bool isRecording = false;
    double recordingElapsedSec = 0.0;
    bool liveviewActive = false;

    // Clear Image Zoom (0% = 1.00x -> 100% = 2.00x)
    float zoomPercent = 0.0f;
    bool timedZoomRunning = false;
    float timedZoomProgress = 0.0f;
    std::string timedZoomLabel;

    // Exposition
    std::string currentIso = "800";
    std::string currentFNumber = "2.8";
    std::string currentShutterSpeed = "1/100";
    std::vector<std::string> isoCandidates = {
        "AUTO", "100", "200", "400", "800", "1600", "3200", "6400", "12800"
    };
    std::vector<std::string> fNumberCandidates = {
        "1.4", "1.8", "2.0", "2.8", "4.0", "5.6", "8.0", "11", "16"
    };
    std::vector<std::string> shutterSpeedCandidates = {
        "1/50", "1/60", "1/100", "1/125", "1/250", "1/500", "1/1000", "1/2000"
    };

    // Mise au point tactile (coordonnees normalisees 0..100)
    bool touchAFSet = false;
    double touchAFX = 50.0;
    double touchAFY = 50.0;

    // Metriques du flux Liveview
    double streamFps = 0.0;
    uint64_t framesReceived = 0;
    uint64_t resyncCount = 0;

    // Bluetooth BLE (Sony RMT-P1BT)
    BleConnectionState bleState = BleConnectionState::Disconnected;
    std::string bleStatusText = "BLE deconnecte";
    std::string bleDeviceName;
    std::vector<BleDiscoveredDevice> bleDiscoveredDevices;
    uint8_t bleZoomSpeed = 0x30;

    // Journal recent des commandes / reponses JSON-RPC
    std::vector<std::string> recentLogs;
};

/**
 * @brief Controleur Wi-Fi natif Sony Camera Remote API (HTTP JSON-RPC + SSDP)
 *        pour Sony Alpha 7R III (ILCE-7RM3) avec mode Simulation integre.
 */
class SonyWifiController {
public:
    SonyWifiController();
    ~SonyWifiController();

    SonyWifiController(const SonyWifiController&) = delete;
    SonyWifiController& operator=(const SonyWifiController&) = delete;

    /**
     * @brief Lance une decouverte SSDP (239.255.255.250:1900) pour ScalarWebAPI:1.
     */
    std::optional<SsdpDiscoveryResult> discoverCamera(int timeoutMs = 1500);

    /**
     * @brief Lance la connexion asynchrone vers la camera (ou bascule en Simulation
     *        si autoSimFallback est vrai et aucune camera ne repond).
     */
    void connectAsync(
        const std::string& ipAddress,
        int port = 8080,
        bool autoSimFallback = true,
        bool runSsdpFirst = false
    );

    /**
     * @brief Active immediatement le mode Simulation / Camera Virtuelle 16:9.
     */
    void startSimulationMode(const std::string& reason = "Mode Simulation actif (aucune a7R III detectee)");

    /**
     * @brief Ferme proprement la connexion, le flux Liveview, le polling et les threads.
     */
    void disconnect();

    /**
     * @brief Controle Bluetooth BLE Sony RMT-P1BT (Clear Image Zoom sans objectif PZ).
     */
    void startBleScan();
    void connectBleDevice(uint64_t bluetoothAddress);
    void disconnectBle();
    void setBleZoomSpeed(uint8_t speed);

    /**
     * @brief Controle direct du zoom camera (BLE prioritaire, sinon Simulation / Wi-Fi actZoom).
     */
    void actZoom(ZoomDirection direction, ZoomMovement movement);

    /**
     * @brief Demarre une sequence de zoom fluide programmable (Push-In / Pull-Out).
     */
    void startTimedZoom(const TimedZoomRequest& request);

    /**
     * @brief Interrompt immediatement toute sequence de zoom programmee et envoie "stop".
     */
    void stopTimedZoom();

    /**
     * @brief Definit le point de mise au point tactile (X, Y dans [0, 100]).
     */
    void setTouchAFPosition(double normX, double normY);
    void cancelTouchAFPosition();

    /**
     * @brief Commandes d'exposition et d'enregistrement video.
     */
    void setIsoSpeedRate(const std::string& iso);
    void setFNumber(const std::string& fNumber);
    void setShutterSpeed(const std::string& shutterSpeed);
    void startMovieRec();
    void stopMovieRec();
    void toggleMovieRec();

    /**
     * @brief Retourne une copie thread-safe de l'etat complet de la camera.
     */
    CameraState getSnapshot() const;

    /**
     * @brief Recupere la derniere trame video (JPEG Wi-Fi ou RGBA Simulation) pour OpenGL.
     */
    bool consumeLatestFrame(LiveviewFrame& outFrame);

    /**
     * @brief Permet de tester le parseur binaire Liveview directement avec des paquets bruts.
     */
    LiveviewParser& getLiveviewParser() noexcept { return liveviewParser_; }

    /**
     * @brief Ajoute une entree informative au journal (ex: module RCP Wi-Fi).
     */
    void logExternal(const std::string& entry);

private:
    // Connexion / sessions reseau
    void connectWorker(std::string ipAddress, int port, bool autoSimFallback, bool runSsdpFirst);
    bool initializeRealCameraSession(const std::string& host, int port, const std::string& basePath);
    void stopAllWorkers();

    // Boucles dediees
    void eventPollingLoop();
    void simulationLoop();
    void timedZoomWorker(TimedZoomRequest request, uint64_t sequenceId);

    // JSON-RPC helpers
    struct RpcResult {
        bool ok = false;
        double latencyMs = 0.0;
        std::string rawJson;
        std::string errorMessage;
    };

    RpcResult sendJsonRpc(const std::string& method, const std::string& paramsJsonArray, int readTimeoutMs = 3000);
    void parseGetEventResponse(const std::string& rawJson);
    std::string fetchHttpText(const std::string& host, int port, const std::string& path, int timeoutMs);

    void appendLog(const std::string& entry);
    void refreshExposureCandidates();
    void setSimulatedZoomClamped(float newZoom);
    void enqueueCommand(std::function<void()> task);
    void commandWorkerLoop();

    LiveviewParser liveviewParser_;
    SonyBleController bleController_;

    mutable std::mutex stateMutex_;
    CameraState state_;

    std::atomic<bool> stopRequested_{false};
    std::atomic<bool> sessionActive_{false};
    std::atomic<int> rpcRequestId_{1};
    std::atomic<bool> simActive_{false};
    std::atomic<bool> simZoomMoving_{false};
    std::atomic<int> simZoomDirection_{0}; // -1 out, 0 idle, +1 in
    std::atomic<bool> recActive_{false};

    // Endpoint HTTP courant
    std::mutex endpointMutex_;
    std::string activeHost_ = "192.168.122.1";
    int activePort_ = 8080;
    std::string activeRpcPath_ = "/sony/camera";

    // File ordonnee de commandes JSON-RPC (evite tout thread detache)
    std::mutex cmdMutex_;
    std::condition_variable cmdCv_;
    std::queue<std::function<void()>> cmdQueue_;
    std::atomic<bool> cmdWorkerStop_{false};
    std::thread cmdThread_;

    // Threads de controle
    std::thread connectThread_;
    std::thread eventThread_;
    std::thread simulationThread_;

    // Sequenceur de zoom programme (acces protege par zoomSeqMutex_)
    std::mutex zoomSeqMutex_;
    std::condition_variable zoomSeqCv_;
    std::thread zoomSeqThread_;
    uint64_t zoomSeqGeneration_ = 0;
    bool zoomSeqRunning_ = false;
    bool zoomSeqMotorActive_ = false;
    ZoomDirection lastZoomDir_ = ZoomDirection::In;

    // Chronometre d'enregistrement
    std::chrono::steady_clock::time_point recStartTime_{};
};

} // namespace sony
