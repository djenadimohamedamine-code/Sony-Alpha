#pragma once

#include "camera/RcpCameraManager.hpp"
#include "camera/SonyWifiController.hpp"
#include "video/VideoEngine.hpp"

#include <array>
#include <string>

struct GLFWwindow;
struct ImDrawList;
struct ImVec2;

namespace ui {

/**
 * @brief Interface Console Broadcast Dark (Dear ImGui) pour piloter la Sony a7R III.
 *
 * Regroupe :
 *  - Une barre RCP 6 Cameras (CAM 1..CAM 6 + Config 6 Cameras) avec basculement Wi-Fi auto.
 *  - Le viewport principal 16:9 avec guides broadcast (Safe Action 90%, Safe Title 80%,
 *    regle des tiers, croix centrale), Touch AF cliquable, pivot zoom numerique et barre CIZ 0-100%.
 *  - Le panneau de controle lateral : exposition immediate (Diaph, ISO, Shutter, REC),
 *    connexion Wi-Fi / SSDP / Simulation, controle zoom camera BLE RMT-P1BT et zoom OpenGL.
 */
class UIController {
public:
    void applyBroadcastTheme();

    /**
     * @brief Dessine l'ensemble de l'interface broadcast pour la frame courante.
     */
    void render(
        GLFWwindow* window,
        sony::SonyWifiController& camera,
        video::VideoEngine& videoEngine,
        rcp::RcpCameraManager& rcpManager
    );

private:
    enum class LeftClickAction {
        TouchAF,
        DigitalZoomPivot
    };

    struct EditableSlotBuffers {
        char name[64]{};
        char ssid[96]{};
        char password[96]{};
        char ip[64]{};
        int port = 8080;
    };

    void renderTopStatusBar(const sony::CameraState& state, const rcp::RcpStatusSnapshot& rcpSnap);
    void renderRcpSwitcherBar(rcp::RcpCameraManager& rcpManager, const rcp::RcpStatusSnapshot& rcpSnap);
    void renderRcpConfigModal(rcp::RcpCameraManager& rcpManager, const rcp::RcpStatusSnapshot& rcpSnap);
    void renderViewportPanel(
        sony::SonyWifiController& camera,
        video::VideoEngine& videoEngine,
        const sony::CameraState& state,
        const rcp::RcpStatusSnapshot& rcpSnap,
        float width,
        float height
    );
    void renderBroadcastOverlays(
        ImDrawList* drawList,
        const ImVec2& imgMin,
        const ImVec2& imgMax,
        const sony::CameraState& state,
        const video::VideoEngine& videoEngine,
        const rcp::RcpStatusSnapshot& rcpSnap
    ) const;
    void renderControlSidebar(
        sony::SonyWifiController& camera,
        video::VideoEngine& videoEngine,
        const sony::CameraState& state,
        const rcp::RcpStatusSnapshot& rcpSnap,
        float width,
        float height
    );

    // Parametres de connexion UI
    char ipBuffer_[64] = "192.168.122.1";
    int portInput_ = 8080;
    std::string lastSyncedCameraIp_ = "192.168.122.1";
    bool autoSimFallback_ = true;

    // Edition configuration RCP 6 Cameras
    bool openConfigModalRequested_ = false;
    bool showRcpPasswords_ = false;
    int rcpScanTargetSlot_ = 0;
    std::array<EditableSlotBuffers, rcp::kMaxRcpCameras> rcpEditBuffers_{};

    // Etat boutons maintenus Zoom Camera (Clean HDMI)
    bool holdingZoomIn_ = false;
    bool holdingZoomOut_ = false;

    // Automate de Zoom Camera programme
    float camZoomDurationSec_ = 5.0f;
    int camZoomModeIdx_ = 0; // 0 = Balayage Continu, 1 = Train d'Impulsions
    int pulseOnMs_ = 90;
    int pulseOffMs_ = 140;
    bool useTargetPercent_ = false;
    float targetZoomPercent_ = 100.0f;

    // Zoom Numerique OpenGL (apercu)
    float digitalTargetZoom_ = 1.6f;
    float digitalDurationSec_ = 2.5f;
    int digitalCurveIdx_ = 3; // EaseInOut par defaut
    float digitalPivotX_ = 0.5f;
    float digitalPivotY_ = 0.5f;
    float sharpenAmount_ = 0.25f;

    // Guides & Interaction Viewport
    bool showSafeAction90_ = true;
    bool showSafeTitle80_ = true;
    bool showRuleOfThirds_ = true;
    bool showCenterCrosshair_ = true;
    LeftClickAction leftClickAction_ = LeftClickAction::TouchAF;
};

} // namespace ui
