#include "ui/UIController.hpp"

#include <imgui.h>
#include <GLFW/glfw3.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <string>

namespace ui {

namespace {

ImU32 colorWithAlpha(ImU32 col, uint8_t alpha) {
    return (col & 0x00FFFFFFu) | (static_cast<ImU32>(alpha) << 24);
}

std::string formatDurationHhMmSs(double totalSec) {
    const int secs = std::max(0, static_cast<int>(totalSec));
    const int h = secs / 3600;
    const int m = (secs % 3600) / 60;
    const int s = secs % 60;
    char buf[32]{};
    std::snprintf(buf, sizeof(buf), "%02d:%02d:%02d", h, m, s);
    return std::string(buf);
}

video::EasingCurve curveFromIndex(int idx) {
    switch (idx) {
        case 0: return video::EasingCurve::Linear;
        case 1: return video::EasingCurve::EaseIn;
        case 2: return video::EasingCurve::EaseOut;
        default: return video::EasingCurve::EaseInOut;
    }
}

void drawCornerBrackets(
    ImDrawList* dl,
    float x,
    float y,
    float halfBox,
    float armLen,
    ImU32 color,
    float thickness
) {
    const float l = x - halfBox;
    const float r = x + halfBox;
    const float t = y - halfBox;
    const float b = y + halfBox;

    // Haut-gauche
    dl->AddLine(ImVec2(l, t), ImVec2(l + armLen, t), color, thickness);
    dl->AddLine(ImVec2(l, t), ImVec2(l, t + armLen), color, thickness);
    // Haut-droite
    dl->AddLine(ImVec2(r, t), ImVec2(r - armLen, t), color, thickness);
    dl->AddLine(ImVec2(r, t), ImVec2(r, t + armLen), color, thickness);
    // Bas-gauche
    dl->AddLine(ImVec2(l, b), ImVec2(l + armLen, b), color, thickness);
    dl->AddLine(ImVec2(l, b), ImVec2(l, b - armLen), color, thickness);
    // Bas-droite
    dl->AddLine(ImVec2(r, b), ImVec2(r - armLen, b), color, thickness);
    dl->AddLine(ImVec2(r, b), ImVec2(r, b - armLen), color, thickness);
}

} // namespace

void UIController::applyBroadcastTheme() {
    ImGui::StyleColorsDark();
    ImGuiStyle& style = ImGui::GetStyle();

    style.WindowPadding = ImVec2(10.0f, 10.0f);
    style.FramePadding = ImVec2(8.0f, 5.0f);
    style.ItemSpacing = ImVec2(8.0f, 6.0f);
    style.WindowRounding = 0.0f;
    style.ChildRounding = 5.0f;
    style.FrameRounding = 4.0f;
    style.GrabRounding = 4.0f;
    style.ScrollbarRounding = 4.0f;
    style.WindowBorderSize = 1.0f;
    style.ChildBorderSize = 1.0f;
    style.FrameBorderSize = 1.0f;

    ImVec4* c = style.Colors;
    c[ImGuiCol_WindowBg]        = ImVec4(0.067f, 0.078f, 0.098f, 1.00f);
    c[ImGuiCol_ChildBg]         = ImVec4(0.094f, 0.110f, 0.137f, 1.00f);
    c[ImGuiCol_Border]          = ImVec4(0.180f, 0.212f, 0.267f, 1.00f);
    c[ImGuiCol_FrameBg]         = ImVec4(0.133f, 0.157f, 0.200f, 1.00f);
    c[ImGuiCol_FrameBgHovered]  = ImVec4(0.180f, 0.220f, 0.285f, 1.00f);
    c[ImGuiCol_FrameBgActive]   = ImVec4(0.220f, 0.275f, 0.360f, 1.00f);
    c[ImGuiCol_Header]          = ImVec4(0.157f, 0.212f, 0.294f, 1.00f);
    c[ImGuiCol_HeaderHovered]   = ImVec4(0.212f, 0.286f, 0.400f, 1.00f);
    c[ImGuiCol_HeaderActive]    = ImVec4(0.255f, 0.345f, 0.486f, 1.00f);
    c[ImGuiCol_Button]          = ImVec4(0.153f, 0.192f, 0.255f, 1.00f);
    c[ImGuiCol_ButtonHovered]   = ImVec4(0.216f, 0.278f, 0.376f, 1.00f);
    c[ImGuiCol_ButtonActive]    = ImVec4(0.275f, 0.365f, 0.502f, 1.00f);
    c[ImGuiCol_SliderGrab]      = ImVec4(0.180f, 0.680f, 0.900f, 1.00f);
    c[ImGuiCol_SliderGrabActive]= ImVec4(0.290f, 0.780f, 0.980f, 1.00f);
    c[ImGuiCol_CheckMark]       = ImVec4(0.180f, 0.780f, 0.960f, 1.00f);
    c[ImGuiCol_PlotHistogram]   = ImVec4(0.145f, 0.655f, 0.890f, 1.00f);
    c[ImGuiCol_Separator]       = ImVec4(0.180f, 0.212f, 0.267f, 1.00f);
}

void UIController::render(
    GLFWwindow* window,
    sony::SonyWifiController& camera,
    video::VideoEngine& videoEngine
) {
    (void)window;
    const sony::CameraState state = camera.getSnapshot();

    const ImGuiViewport* mainVp = ImGui::GetMainViewport();
    ImGui::SetNextWindowPos(mainVp->WorkPos);
    ImGui::SetNextWindowSize(mainVp->WorkSize);

    const ImGuiWindowFlags rootFlags =
        ImGuiWindowFlags_NoTitleBar |
        ImGuiWindowFlags_NoCollapse |
        ImGuiWindowFlags_NoResize |
        ImGuiWindowFlags_NoMove |
        ImGuiWindowFlags_NoBringToFrontOnFocus |
        ImGuiWindowFlags_NoNavFocus;

    ImGui::Begin("BroadcastConsoleRoot", nullptr, rootFlags);

    renderTopStatusBar(state);
    ImGui::Separator();

    const ImVec2 avail = ImGui::GetContentRegionAvail();
    const float sidebarWidth = std::clamp(avail.x * 0.30f, 360.0f, 450.0f);
    const float viewportWidth = std::max(320.0f, avail.x - sidebarWidth - 8.0f);

    renderViewportPanel(camera, videoEngine, state, viewportWidth, avail.y);
    ImGui::SameLine();
    renderControlSidebar(camera, videoEngine, state, sidebarWidth, avail.y);

    ImGui::End();
}

void UIController::renderTopStatusBar(const sony::CameraState& state) {
    ImGui::BeginGroup();

    // Voyant d'etat connexion
    ImVec4 badgeColor(0.55f, 0.55f, 0.58f, 1.0f);
    const char* badgeText = "DECONNECTE";
    switch (state.connectionState) {
        case sony::ConnectionState::Connected:
            badgeColor = ImVec4(0.14f, 0.82f, 0.42f, 1.0f);
            badgeText = "WI-FI ACTIF";
            break;
        case sony::ConnectionState::Simulated:
            badgeColor = ImVec4(0.95f, 0.65f, 0.14f, 1.0f);
            badgeText = "SIMULATION";
            break;
        case sony::ConnectionState::Connecting:
            badgeColor = ImVec4(0.95f, 0.82f, 0.22f, 1.0f);
            badgeText = "CONNEXION...";
            break;
        case sony::ConnectionState::Disconnected:
            badgeColor = ImVec4(0.85f, 0.25f, 0.25f, 1.0f);
            badgeText = "HORS LIGNE";
            break;
    }

    ImGui::TextColored(ImVec4(0.85f, 0.90f, 0.98f, 1.0f), "MIMO_ALPHA | SONY ILCE-7RM3 | 1080P CLEAN HDMI");
    ImGui::SameLine(0.0f, 20.0f);
    ImGui::TextColored(badgeColor, "[%s]", badgeText);
    ImGui::SameLine(0.0f, 14.0f);
    ImGui::TextDisabled("%s", state.statusText.c_str());

    ImGui::SameLine(0.0f, 24.0f);
    ImGui::Text("Latence: %.1f ms", state.latencyMs);
    ImGui::SameLine(0.0f, 18.0f);
    ImGui::Text("Flux: %.1f FPS", state.streamFps);
    ImGui::SameLine(0.0f, 18.0f);

    if (state.batteryPercent >= 0) {
        const ImVec4 battCol = (state.batteryPercent > 25)
            ? ImVec4(0.20f, 0.82f, 0.45f, 1.0f)
            : ImVec4(0.95f, 0.30f, 0.25f, 1.0f);
        ImGui::TextColored(battCol, "BAT: %d%%", state.batteryPercent);
    } else {
        ImGui::TextDisabled("BAT: --%%");
    }

    if (state.isRecording) {
        ImGui::SameLine(0.0f, 24.0f);
        const bool blink = (static_cast<int>(ImGui::GetTime() * 2.5) % 2) == 0;
        const ImVec4 recCol = blink ? ImVec4(0.98f, 0.16f, 0.16f, 1.0f) : ImVec4(0.65f, 0.12f, 0.12f, 1.0f);
        ImGui::TextColored(recCol, "● REC %s", formatDurationHhMmSs(state.recordingElapsedSec).c_str());
    }

    ImGui::EndGroup();
}

void UIController::renderViewportPanel(
    sony::SonyWifiController& camera,
    video::VideoEngine& videoEngine,
    const sony::CameraState& state,
    float width,
    float height
) {
    ImGui::BeginChild("BroadcastViewportPane", ImVec2(width, height), ImGuiChildFlags_Borders, ImGuiWindowFlags_NoScrollbar);

    const float footerHeight = 62.0f;
    const ImVec2 innerAvail = ImGui::GetContentRegionAvail();
    const float videoAreaW = std::max(160.0f, innerAvail.x);
    const float videoAreaH = std::max(90.0f, innerAvail.y - footerHeight);

    // Maintien strict du ratio 16:9 Clean HDMI
    float drawW = videoAreaW;
    float drawH = drawW * (9.0f / 16.0f);
    if (drawH > videoAreaH) {
        drawH = videoAreaH;
        drawW = drawH * (16.0f / 9.0f);
    }

    const ImVec2 cursorStart = ImGui::GetCursorScreenPos();
    const float offsetX = (videoAreaW - drawW) * 0.5f;
    const float offsetY = (videoAreaH - drawH) * 0.5f;
    const ImVec2 imgPos(cursorStart.x + offsetX, cursorStart.y + offsetY);
    const ImVec2 imgMax(imgPos.x + drawW, imgPos.y + drawH);

    // Fond noir broadcast autour de l'image 16:9
    ImDrawList* dl = ImGui::GetWindowDrawList();
    dl->AddRectFilled(
        cursorStart,
        ImVec2(cursorStart.x + videoAreaW, cursorStart.y + videoAreaH),
        IM_COL32(8, 10, 13, 255)
    );

    ImGui::SetCursorScreenPos(imgPos);
    const ImTextureID texId = (ImTextureID)(uintptr_t)videoEngine.getOutputTextureId();
    ImGui::Image(texId, ImVec2(drawW, drawH), ImVec2(0.0f, 0.0f), ImVec2(1.0f, 1.0f));

    // Gestion du clic directement sur le retour Live View (Touch AF & Pivot Zoom OpenGL)
    if (ImGui::IsItemHovered()) {
        const ImVec2 mouse = ImGui::GetIO().MousePos;
        const float uPreview = std::clamp((mouse.x - imgPos.x) / drawW, 0.0f, 1.0f);
        const float vPreview = std::clamp((mouse.y - imgPos.y) / drawH, 0.0f, 1.0f);

        const auto& interp = videoEngine.getInterpolator();
        const video::CropWindow crop = video::ZoomInterpolator::computeCropWindow(
            interp.getCurrentZoom(),
            interp.getCurrentPivotX(),
            interp.getCurrentPivotY()
        );
        const float sensorU = crop.uvMinX + uPreview * (crop.uvMaxX - crop.uvMinX);
        const float sensorV = crop.uvMinY + vPreview * (crop.uvMaxY - crop.uvMinY);

        const bool leftClicked = ImGui::IsMouseClicked(ImGuiMouseButton_Left);
        const bool rightClicked = ImGui::IsMouseClicked(ImGuiMouseButton_Right);
        const bool ctrlHeld = ImGui::GetIO().KeyCtrl;

        if (rightClicked || (leftClicked && leftClickAction_ == LeftClickAction::DigitalZoomPivot && !ctrlHeld)) {
            digitalPivotX_ = sensorU;
            digitalPivotY_ = sensorV;
            auto& mutableInterp = videoEngine.getInterpolator();
            if (mutableInterp.getCurrentZoom() > 1.02f) {
                mutableInterp.startTransition(
                    mutableInterp.getCurrentZoom(),
                    digitalPivotX_,
                    digitalPivotY_,
                    0.35f,
                    video::EasingCurve::EaseOut
                );
            } else {
                mutableInterp.setPivotImmediate(digitalPivotX_, digitalPivotY_);
            }
        } else if (leftClicked) {
            camera.setTouchAFPosition(
                static_cast<double>(sensorU) * 100.0,
                static_cast<double>(sensorV) * 100.0
            );
        }
    }

    renderBroadcastOverlays(dl, imgPos, imgMax, state, videoEngine);

    // Pied de viewport : barre de progression Clear Image Zoom (0% a 100%)
    ImGui::SetCursorScreenPos(ImVec2(cursorStart.x, cursorStart.y + videoAreaH + 6.0f));
    const float cizMultiplier = 1.0f + (state.zoomPercent / 100.0f);
    const float digZoom = videoEngine.getInterpolator().getCurrentZoom();

    ImGui::Text(
        "Clear Image Zoom (HDMI Out): %.1f%% (%.2fx)   |   Zoom Apercu OpenGL: %.2fx   |   Clic G: %s | Clic D: Pivot",
        state.zoomPercent,
        cizMultiplier,
        digZoom,
        (leftClickAction_ == LeftClickAction::TouchAF) ? "Touch AF" : "Pivot Zoom"
    );

    char barLabel[64]{};
    std::snprintf(barLabel, sizeof(barLabel), "CIZ %.0f%% (%.2fx / 2.00x)", state.zoomPercent, cizMultiplier);
    ImGui::ProgressBar(state.zoomPercent / 100.0f, ImVec2(videoAreaW, 18.0f), barLabel);

    ImGui::EndChild();
}

void UIController::renderBroadcastOverlays(
    ImDrawList* dl,
    const ImVec2& imgMin,
    const ImVec2& imgMax,
    const sony::CameraState& state,
    const video::VideoEngine& videoEngine
) const {
    const float w = imgMax.x - imgMin.x;
    const float h = imgMax.y - imgMin.y;

    // Cadre video net
    dl->AddRect(imgMin, imgMax, IM_COL32(60, 72, 92, 220), 0.0f, 0, 1.0f);

    // Regle des tiers
    if (showRuleOfThirds_) {
        const ImU32 gridCol = IM_COL32(200, 220, 245, 70);
        for (int i = 1; i <= 2; ++i) {
            const float x = imgMin.x + w * (static_cast<float>(i) / 3.0f);
            const float y = imgMin.y + h * (static_cast<float>(i) / 3.0f);
            dl->AddLine(ImVec2(x, imgMin.y), ImVec2(x, imgMax.y), gridCol, 1.0f);
            dl->AddLine(ImVec2(imgMin.x, y), ImVec2(imgMax.x, y), gridCol, 1.0f);
        }
    }

    // Safe Action 90%
    if (showSafeAction90_) {
        const float mx = w * 0.05f;
        const float my = h * 0.05f;
        const ImU32 safeActionCol = IM_COL32(80, 210, 240, 135);
        dl->AddRect(ImVec2(imgMin.x + mx, imgMin.y + my), ImVec2(imgMax.x - mx, imgMax.y - my), safeActionCol, 0.0f, 0, 1.2f);
        dl->AddText(ImVec2(imgMin.x + mx + 6.0f, imgMin.y + my + 4.0f), safeActionCol, "SAFE ACTION 90%");
    }

    // Safe Title 80%
    if (showSafeTitle80_) {
        const float mx = w * 0.10f;
        const float my = h * 0.10f;
        const ImU32 safeTitleCol = IM_COL32(245, 190, 65, 135);
        dl->AddRect(ImVec2(imgMin.x + mx, imgMin.y + my), ImVec2(imgMax.x - mx, imgMax.y - my), safeTitleCol, 0.0f, 0, 1.2f);
        dl->AddText(ImVec2(imgMin.x + mx + 6.0f, imgMin.y + my + 4.0f), safeTitleCol, "SAFE TITLE 80%");
    }

    // Croix centrale
    if (showCenterCrosshair_) {
        const float cx = imgMin.x + w * 0.5f;
        const float cy = imgMin.y + h * 0.5f;
        const ImU32 crossCol = IM_COL32(255, 255, 255, 165);
        dl->AddLine(ImVec2(cx - 14.0f, cy), ImVec2(cx + 14.0f, cy), crossCol, 1.5f);
        dl->AddLine(ImVec2(cx, cy - 14.0f), ImVec2(cx, cy + 14.0f), crossCol, 1.5f);
    }

    // Projection des coordonnees capteur -> ecran en tenant compte du zoom numerique OpenGL
    const auto& interp = videoEngine.getInterpolator();
    const video::CropWindow crop = video::ZoomInterpolator::computeCropWindow(
        interp.getCurrentZoom(),
        interp.getCurrentPivotX(),
        interp.getCurrentPivotY()
    );
    const float spanX = std::max(0.0001f, crop.uvMaxX - crop.uvMinX);
    const float spanY = std::max(0.0001f, crop.uvMaxY - crop.uvMinY);

    // Reticule Touch AF (vert emeraude)
    if (state.touchAFSet) {
        const float sx = (static_cast<float>(state.touchAFX) / 100.0f - crop.uvMinX) / spanX;
        const float sy = (static_cast<float>(state.touchAFY) / 100.0f - crop.uvMinY) / spanY;
        if (sx >= 0.0f && sx <= 1.0f && sy >= 0.0f && sy <= 1.0f) {
            const float px = imgMin.x + sx * w;
            const float py = imgMin.y + sy * h;
            const ImU32 afCol = IM_COL32(65, 245, 130, 235);
            drawCornerBrackets(dl, px, py, 22.0f, 8.0f, afCol, 2.0f);
            dl->AddText(ImVec2(px + 26.0f, py - 8.0f), afCol, "AF");
        }
    }

    // Marqueur Pivot Zoom Numerique (cyan)
    {
        const float pxNorm = (interp.getCurrentPivotX() - crop.uvMinX) / spanX;
        const float pyNorm = (interp.getCurrentPivotY() - crop.uvMinY) / spanY;
        if (pxNorm >= 0.0f && pxNorm <= 1.0f && pyNorm >= 0.0f && pyNorm <= 1.0f) {
            const float px = imgMin.x + pxNorm * w;
            const float py = imgMin.y + pyNorm * h;
            const ImU32 pivotCol = IM_COL32(45, 200, 255, 210);
            dl->AddCircle(ImVec2(px, py), 8.0f, pivotCol, 16, 1.5f);
            dl->AddCircleFilled(ImVec2(px, py), 2.5f, pivotCol);
        }
    }

    // Tally REC visuel sur la bordure du moniteur
    if (state.isRecording) {
        dl->AddRect(imgMin, imgMax, colorWithAlpha(IM_COL32(235, 35, 35, 255), 220), 0.0f, 0, 3.0f);
    }
}

void UIController::renderControlSidebar(
    sony::SonyWifiController& camera,
    video::VideoEngine& videoEngine,
    const sony::CameraState& state,
    float width,
    float height
) {
    ImGui::BeginChild("BroadcastSidebarPane", ImVec2(width, height), ImGuiChildFlags_Borders);

    // =========================================================================
    // 1. CONNEXION WI-FI & TELEMETRIE
    // =========================================================================
    if (ImGui::CollapsingHeader("CONNEXION WI-FI SONY a7R III", ImGuiTreeNodeFlags_DefaultOpen)) {
        ImGui::SetNextItemWidth(155.0f);
        ImGui::InputText("IP Camera", ipBuffer_, sizeof(ipBuffer_));
        ImGui::SameLine();
        ImGui::SetNextItemWidth(68.0f);
        ImGui::InputInt("Port", &portInput_, 0, 0);
        portInput_ = std::clamp(portInput_, 1, 65535);

        if (ImGui::Button("Connecter", ImVec2(105.0f, 0.0f))) {
            camera.connectAsync(ipBuffer_, portInput_, autoSimFallback_, false);
        }
        ImGui::SameLine();
        if (ImGui::Button("Scan SSDP", ImVec2(95.0f, 0.0f))) {
            camera.connectAsync(ipBuffer_, portInput_, autoSimFallback_, true);
        }
        ImGui::SameLine();
        if (ImGui::Button("Deconnecter", ImVec2(105.0f, 0.0f))) {
            camera.disconnect();
        }

        ImGui::Checkbox("Auto Simulation si hors ligne", &autoSimFallback_);
        ImGui::SameLine();
        if (ImGui::SmallButton("Forcer Simulation")) {
            camera.startSimulationMode("Mode Simulation force par operateur");
        }

        if (state.batteryPercent >= 0) {
            char battTxt[32]{};
            std::snprintf(battTxt, sizeof(battTxt), "Batterie: %d%%", state.batteryPercent);
            ImGui::ProgressBar(static_cast<float>(state.batteryPercent) / 100.0f, ImVec2(-1.0f, 16.0f), battTxt);
        }
    }

    ImGui::Spacing();

    // =========================================================================
    // 2. ZOOM CAMERA BLE (SONY RMT-P1BT - CLEAR IMAGE ZOOM SANS OBJECTIF PZ)
    // =========================================================================
    if (ImGui::CollapsingHeader("ZOOM CAMERA BLE (SONY RMT-P1BT)", ImGuiTreeNodeFlags_DefaultOpen)) {
        ImVec4 bleCol(0.65f, 0.68f, 0.74f, 1.0f);
        if (state.bleState == sony::BleConnectionState::Connected) {
            bleCol = ImVec4(0.18f, 0.85f, 0.45f, 1.0f);
        } else if (state.bleState == sony::BleConnectionState::Scanning ||
                   state.bleState == sony::BleConnectionState::Connecting) {
            bleCol = ImVec4(0.95f, 0.80f, 0.22f, 1.0f);
        } else if (state.bleState == sony::BleConnectionState::Unavailable) {
            bleCol = ImVec4(0.92f, 0.30f, 0.28f, 1.0f);
        }
        ImGui::TextColored(bleCol, "BLE: %s", state.bleStatusText.c_str());

        const float bleHalfW = (ImGui::GetContentRegionAvail().x - 8.0f) * 0.5f;
        const bool bleBusy =
            (state.bleState == sony::BleConnectionState::Scanning ||
             state.bleState == sony::BleConnectionState::Connecting);
        if (bleBusy) {
            ImGui::BeginDisabled();
        }
        if (ImGui::Button(state.bleState == sony::BleConnectionState::Scanning ? "Scan BLE..." : "Scanner BLE",
                          ImVec2(bleHalfW, 0.0f))) {
            camera.startBleScan();
        }
        if (bleBusy) {
            ImGui::EndDisabled();
        }
        ImGui::SameLine();
        ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.45f, 0.18f, 0.18f, 1.0f));
        if (ImGui::Button("Off BLE", ImVec2(bleHalfW, 0.0f))) {
            camera.disconnectBle();
        }
        ImGui::PopStyleColor();

        if (state.bleState != sony::BleConnectionState::Connected && !state.bleDiscoveredDevices.empty()) {
            ImGui::TextDisabled("Boitiers BLE detectes :");
            for (size_t i = 0; i < state.bleDiscoveredDevices.size(); ++i) {
                const auto& dev = state.bleDiscoveredDevices[i];
                char devLabel[160]{};
                if (dev.isPaired) {
                    std::snprintf(devLabel, sizeof(devLabel), "Connecter: %s [Jumele]##ble_%zu", dev.name.c_str(), i);
                } else {
                    std::snprintf(devLabel, sizeof(devLabel), "Connecter: %s (%d dBm)##ble_%zu", dev.name.c_str(), dev.rssi, i);
                }
                if (ImGui::Button(devLabel, ImVec2(-1.0f, 0.0f))) {
                    camera.connectBleDevice(dev.address);
                }
            }
        }

        int bleSpeedInt = static_cast<int>(state.bleZoomSpeed);
        const int speedPct = static_cast<int>(std::round(
            (static_cast<double>(std::clamp(bleSpeedInt, 0x10, 0x7F) - 0x10) / static_cast<double>(0x7F - 0x10)) * 100.0
        ));
        char speedFormat[48]{};
        std::snprintf(speedFormat, sizeof(speedFormat), "0x%02X (%d%%%%)", bleSpeedInt, speedPct);
        if (ImGui::SliderInt("Vitesse BLE", &bleSpeedInt, 0x10, 0x7F, speedFormat)) {
            camera.setBleZoomSpeed(static_cast<uint8_t>(bleSpeedInt));
        }

        ImGui::Spacing();
        const float btnHalfW = (ImGui::GetContentRegionAvail().x - 8.0f) * 0.5f;

        // Bouton maintenu PULL-OUT (-)
        ImGui::Button("PULL-OUT (-)", ImVec2(btnHalfW, 38.0f));
        if (ImGui::IsItemActivated()) {
            holdingZoomOut_ = true;
            camera.actZoom(sony::ZoomDirection::Out, sony::ZoomMovement::Start);
        }
        if (ImGui::IsItemDeactivated() || (holdingZoomOut_ && !ImGui::IsMouseDown(ImGuiMouseButton_Left))) {
            if (holdingZoomOut_) {
                holdingZoomOut_ = false;
                camera.actZoom(sony::ZoomDirection::Out, sony::ZoomMovement::Stop);
            }
        }

        ImGui::SameLine();

        // Bouton maintenu PUSH-IN (+)
        ImGui::Button("PUSH-IN (+)", ImVec2(btnHalfW, 38.0f));
        if (ImGui::IsItemActivated()) {
            holdingZoomIn_ = true;
            camera.actZoom(sony::ZoomDirection::In, sony::ZoomMovement::Start);
        }
        if (ImGui::IsItemDeactivated() || (holdingZoomIn_ && !ImGui::IsMouseDown(ImGuiMouseButton_Left))) {
            if (holdingZoomIn_) {
                holdingZoomIn_ = false;
                camera.actZoom(sony::ZoomDirection::In, sony::ZoomMovement::Stop);
            }
        }

        // Micro-pas 1shot
        if (ImGui::Button("1-Shot (-)", ImVec2(btnHalfW, 0.0f))) {
            camera.actZoom(sony::ZoomDirection::Out, sony::ZoomMovement::OneShot);
        }
        ImGui::SameLine();
        if (ImGui::Button("1-Shot (+)", ImVec2(btnHalfW, 0.0f))) {
            camera.actZoom(sony::ZoomDirection::In, sony::ZoomMovement::OneShot);
        }

        ImGui::SeparatorText("Automate de Zoom Fluide (Push-In / Pull-Out)");
        ImGui::SliderFloat("Duree (s)", &camZoomDurationSec_, 1.0f, 10.0f, "%.1f s");

        const char* zoomModes[] = {"Balayage Continu", "Train d'Impulsions"};
        ImGui::Combo("Mode Sequenceur", &camZoomModeIdx_, zoomModes, 2);

        if (camZoomModeIdx_ == 1) {
            ImGui::SliderInt("Impulsion ON (ms)", &pulseOnMs_, 35, 300);
            ImGui::SliderInt("Pause OFF (ms)", &pulseOffMs_, 40, 500);
        }

        ImGui::Checkbox("Arret sur position cible (%)", &useTargetPercent_);
        if (useTargetPercent_) {
            ImGui::SliderFloat("Cible CIZ", &targetZoomPercent_, 0.0f, 100.0f, "%.0f %%");
        }

        const float thirdW = (ImGui::GetContentRegionAvail().x - 16.0f) / 3.0f;
        if (ImGui::Button("Auto Push-In", ImVec2(thirdW, 30.0f))) {
            sony::TimedZoomRequest req;
            req.direction = sony::ZoomDirection::In;
            req.mode = (camZoomModeIdx_ == 1)
                ? sony::TimedZoomMode::PulseTrain
                : sony::TimedZoomMode::ContinuousSweep;
            req.durationSec = camZoomDurationSec_;
            req.useTargetPercent = useTargetPercent_;
            req.targetPercent = targetZoomPercent_;
            req.pulseOnMs = pulseOnMs_;
            req.pulseOffMs = pulseOffMs_;
            req.bleSpeed = state.bleZoomSpeed;
            camera.startTimedZoom(req);
        }
        ImGui::SameLine();
        if (ImGui::Button("Auto Pull-Out", ImVec2(thirdW, 30.0f))) {
            sony::TimedZoomRequest req;
            req.direction = sony::ZoomDirection::Out;
            req.mode = (camZoomModeIdx_ == 1)
                ? sony::TimedZoomMode::PulseTrain
                : sony::TimedZoomMode::ContinuousSweep;
            req.durationSec = camZoomDurationSec_;
            req.useTargetPercent = useTargetPercent_;
            req.targetPercent = targetZoomPercent_;
            req.pulseOnMs = pulseOnMs_;
            req.pulseOffMs = pulseOffMs_;
            req.bleSpeed = state.bleZoomSpeed;
            camera.startTimedZoom(req);
        }
        ImGui::SameLine();
        ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.68f, 0.16f, 0.16f, 1.0f));
        ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.84f, 0.22f, 0.22f, 1.0f));
        if (ImGui::Button("STOP", ImVec2(thirdW, 30.0f))) {
            camera.stopTimedZoom();
        }
        ImGui::PopStyleColor(2);

        if (state.timedZoomRunning) {
            ImGui::ProgressBar(
                state.timedZoomProgress,
                ImVec2(-1.0f, 16.0f),
                state.timedZoomLabel.c_str()
            );
        }
    }

    ImGui::Spacing();

    // =========================================================================
    // 3. ZOOM NUMERIQUE APERCU (OPENGL SHADER GLSL)
    // =========================================================================
    if (ImGui::CollapsingHeader("ZOOM NUMERIQUE APERCU (OPENGL)", ImGuiTreeNodeFlags_DefaultOpen)) {
        auto& interp = videoEngine.getInterpolator();

        if (ImGui::SliderFloat("Facteur Cible", &digitalTargetZoom_, 1.0f, 4.0f, "%.2fx")) {
            if (!interp.isAnimating()) {
                interp.setZoomImmediate(digitalTargetZoom_);
            }
        }
        ImGui::SliderFloat("Duree Transition", &digitalDurationSec_, 0.5f, 10.0f, "%.1f s");

        const char* curves[] = {"Linear", "Ease-In", "Ease-Out", "Ease-In-Out"};
        ImGui::Combo("Courbe Bezier", &digitalCurveIdx_, curves, 4);

        if (ImGui::SliderFloat("Nettete GLSL", &sharpenAmount_, 0.0f, 1.0f, "%.2f")) {
            videoEngine.setSharpenAmount(sharpenAmount_);
        }

        int fboPresetIdx = (videoEngine.getOutputWidth() >= 1920u) ? 1 : 0;
        const char* fboPresets[] = {"1280x720 (Studio HD)", "1920x1080 (Full HD)"};
        if (ImGui::Combo("Resolution FBO", &fboPresetIdx, fboPresets, 2)) {
            videoEngine.setOutputPreset(
                fboPresetIdx == 1
                    ? video::OutputResolution::FullHD1080
                    : video::OutputResolution::HD720
            );
        }

        ImGui::Text("Pivot actif: X=%.2f  Y=%.2f", interp.getCurrentPivotX(), interp.getCurrentPivotY());
        ImGui::SameLine();
        if (ImGui::SmallButton("Centrer")) {
            digitalPivotX_ = 0.5f;
            digitalPivotY_ = 0.5f;
            interp.setPivotImmediate(0.5f, 0.5f);
        }

        if (ImGui::Button("Lancer Transition", ImVec2(-1.0f, 0.0f))) {
            interp.startTransition(
                digitalTargetZoom_,
                digitalPivotX_,
                digitalPivotY_,
                digitalDurationSec_,
                curveFromIndex(digitalCurveIdx_)
            );
        }

        const float halfW = (ImGui::GetContentRegionAvail().x - 8.0f) * 0.5f;
        if (ImGui::Button("Preset 1 (1.5x)", ImVec2(halfW, 0.0f))) {
            digitalTargetZoom_ = 1.50f;
            interp.startTransition(1.50f, digitalPivotX_, digitalPivotY_, 3.0f, video::EasingCurve::EaseInOut);
        }
        ImGui::SameLine();
        if (ImGui::Button("Preset 2 (2.5x)", ImVec2(halfW, 0.0f))) {
            digitalTargetZoom_ = 2.50f;
            interp.startTransition(2.50f, digitalPivotX_, digitalPivotY_, 1.5f, video::EasingCurve::EaseOut);
        }

        if (ImGui::Button("Slow Push-In", ImVec2(halfW, 0.0f))) {
            digitalTargetZoom_ = 1.80f;
            interp.triggerSlowPushIn(digitalPivotX_, digitalPivotY_);
        }
        ImGui::SameLine();
        if (ImGui::Button("Punch-In", ImVec2(halfW, 0.0f))) {
            digitalTargetZoom_ = 2.50f;
            interp.triggerPunchIn(digitalPivotX_, digitalPivotY_);
        }

        if (ImGui::Button("Ken Burns", ImVec2(halfW, 0.0f))) {
            digitalTargetZoom_ = 1.75f;
            interp.triggerKenBurns(digitalPivotX_, digitalPivotY_);
        }
        ImGui::SameLine();
        if (ImGui::Button("Reset 1.0x", ImVec2(halfW, 0.0f))) {
            digitalTargetZoom_ = 1.0f;
            digitalPivotX_ = 0.5f;
            digitalPivotY_ = 0.5f;
            interp.triggerReset();
        }
    }

    ImGui::Spacing();

    // =========================================================================
    // 4. EXPOSITION & ENREGISTREMENT REC
    // =========================================================================
    if (ImGui::CollapsingHeader("EXPOSITION & ENREGISTREMENT", ImGuiTreeNodeFlags_DefaultOpen)) {
        // ISO
        if (ImGui::BeginCombo("ISO", state.currentIso.c_str())) {
            for (const auto& candidate : state.isoCandidates) {
                const bool selected = (candidate == state.currentIso);
                if (ImGui::Selectable(candidate.c_str(), selected)) {
                    camera.setIsoSpeedRate(candidate);
                }
                if (selected) ImGui::SetItemDefaultFocus();
            }
            ImGui::EndCombo();
        }

        // Ouverture (f/)
        const std::string fDisplay = "f/" + state.currentFNumber;
        if (ImGui::BeginCombo("Ouverture", fDisplay.c_str())) {
            for (const auto& candidate : state.fNumberCandidates) {
                const bool selected = (candidate == state.currentFNumber);
                const std::string label = "f/" + candidate;
                if (ImGui::Selectable(label.c_str(), selected)) {
                    camera.setFNumber(candidate);
                }
                if (selected) ImGui::SetItemDefaultFocus();
            }
            ImGui::EndCombo();
        }

        // Vitesse
        if (ImGui::BeginCombo("Vitesse", state.currentShutterSpeed.c_str())) {
            for (const auto& candidate : state.shutterSpeedCandidates) {
                const bool selected = (candidate == state.currentShutterSpeed);
                if (ImGui::Selectable(candidate.c_str(), selected)) {
                    camera.setShutterSpeed(candidate);
                }
                if (selected) ImGui::SetItemDefaultFocus();
            }
            ImGui::EndCombo();
        }

        ImGui::Spacing();

        // Gros bouton REC rouge broadcast
        if (state.isRecording) {
            ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.86f, 0.14f, 0.14f, 1.0f));
            ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.95f, 0.22f, 0.22f, 1.0f));
            ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(0.70f, 0.10f, 0.10f, 1.0f));
            const std::string label = "■ STOP REC  (" + formatDurationHhMmSs(state.recordingElapsedSec) + ")";
            if (ImGui::Button(label.c_str(), ImVec2(-1.0f, 44.0f))) {
                camera.stopMovieRec();
            }
            ImGui::PopStyleColor(3);
        } else {
            ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.62f, 0.12f, 0.12f, 1.0f));
            ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.82f, 0.18f, 0.18f, 1.0f));
            ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(0.50f, 0.08f, 0.08f, 1.0f));
            if (ImGui::Button("● REC (START MOVIE)", ImVec2(-1.0f, 44.0f))) {
                camera.startMovieRec();
            }
            ImGui::PopStyleColor(3);
        }
    }

    ImGui::Spacing();

    // =========================================================================
    // 5. GUIDES BROADCAST & JOURNAL JSON-RPC
    // =========================================================================
    if (ImGui::CollapsingHeader("GUIDES & INTERACTION VIEWPORT")) {
        ImGui::Checkbox("Safe Action (90%)", &showSafeAction90_);
        ImGui::SameLine();
        ImGui::Checkbox("Safe Title (80%)", &showSafeTitle80_);
        ImGui::Checkbox("Regle des tiers", &showRuleOfThirds_);
        ImGui::SameLine();
        ImGui::Checkbox("Croix centrale", &showCenterCrosshair_);

        int clickIdx = (leftClickAction_ == LeftClickAction::TouchAF) ? 0 : 1;
        const char* clickModes[] = {"Touch AF (setTouchAFPosition)", "Pivot Zoom OpenGL"};
        if (ImGui::Combo("Clic Gauche", &clickIdx, clickModes, 2)) {
            leftClickAction_ = (clickIdx == 0)
                ? LeftClickAction::TouchAF
                : LeftClickAction::DigitalZoomPivot;
        }
        if (ImGui::SmallButton("Annuler Touch AF")) {
            camera.cancelTouchAFPosition();
        }
    }

    if (ImGui::CollapsingHeader("JOURNAL RPC & FLUX")) {
        ImGui::TextDisabled("Trames: %llu | Resyncs: %llu",
                            static_cast<unsigned long long>(state.framesReceived),
                            static_cast<unsigned long long>(state.resyncCount));
        ImGui::BeginChild("RpcLogScroll", ImVec2(-1.0f, 130.0f), ImGuiChildFlags_Borders);
        for (const auto& line : state.recentLogs) {
            ImGui::TextUnformatted(line.c_str());
        }
        if (ImGui::GetScrollY() >= ImGui::GetScrollMaxY()) {
            ImGui::SetScrollHereY(1.0f);
        }
        ImGui::EndChild();
    }

    ImGui::EndChild();
}

} // namespace ui
