#include "camera/LiveviewParser.hpp"
#include "camera/RcpCameraManager.hpp"
#include "camera/SonyBleController.hpp"
#include "camera/SonyWifiController.hpp"
#include "network/WindowsWifiSwitcher.hpp"
#include "ui/UIController.hpp"
#include "video/VideoEngine.hpp"

#include <imgui.h>
#include <imgui_impl_glfw.h>
#include <imgui_impl_opengl3.h>
#include <GLFW/glfw3.h>

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <vector>

namespace {

void glfwErrorCallback(int error, const char* description) {
    std::fprintf(stderr, "GLFW Error (%d): %s\n", error, description);
}

// Verification interne sans GPU (ex: --self-test en CI) :
// valide le parseur binaire Sony Liveview (resynchronisation + header 8+128 octets)
// et les courbes de Bezier de ZoomInterpolator.
int runSelfTests() {
    sony::LiveviewParser parser;

    // 1. Paquet valide precede d'octets parasites pour tester la resynchronisation
    std::vector<uint8_t> packet = {0x11, 0x22, 0xFF, 0x99, 0x00};

    // Common Header (8 octets) : 0xFF, type=0x01, seq=42, ts=1000
    packet.push_back(0xFF);
    packet.push_back(0x01);
    packet.push_back(0x00);
    packet.push_back(0x2A);
    packet.push_back(0x00);
    packet.push_back(0x00);
    packet.push_back(0x03);
    packet.push_back(0xE8);

    // Payload Header (128 octets) : "$5hy" + taille 3 octets (6) + padding (2)
    packet.push_back(0x24);
    packet.push_back(0x35);
    packet.push_back(0x68);
    packet.push_back(0x79);
    packet.push_back(0x00);
    packet.push_back(0x00);
    packet.push_back(0x06);
    packet.push_back(0x02);
    packet.resize(packet.size() + 120, 0x00);

    // Payload JPEG minimal (SOI + EOI) + 2 octets de padding
    const uint8_t fakeJpeg[6] = {0xFF, 0xD8, 0xFF, 0xE0, 0xFF, 0xD9};
    packet.insert(packet.end(), fakeJpeg, fakeJpeg + 6);
    packet.push_back(0xAA);
    packet.push_back(0xBB);

    parser.feedBytes(packet.data(), 19);
    parser.feedBytes(packet.data() + 19, packet.size() - 19);

    sony::LiveviewFrame outFrame;
    if (!parser.consumeLatestFrame(outFrame)) {
        std::fprintf(stderr, "SELF-TEST FAILED: LiveviewParser n'a pas extrait la trame JPEG.\n");
        return 1;
    }
    if (outFrame.sequenceNumber != 42 || outFrame.timestampMs != 1000 || outFrame.jpegData.size() != 6) {
        std::fprintf(stderr, "SELF-TEST FAILED: champs LiveviewFrame invalides.\n");
        return 1;
    }

    // 2. Test ZoomInterpolator Bezier
    video::ZoomInterpolator interp;
    interp.startTransition(2.0f, 0.75f, 0.25f, 1.0f, video::EasingCurve::EaseInOut);
    interp.update(0.5f);
    if (std::abs(interp.getCurrentZoom() - 1.5f) > 0.05f) {
        std::fprintf(stderr, "SELF-TEST FAILED: interpolation EaseInOut mi-parcours incorrecte.\n");
        return 1;
    }
    interp.update(0.6f);
    if (std::abs(interp.getCurrentZoom() - 2.0f) > 1e-4f || interp.isAnimating()) {
        std::fprintf(stderr, "SELF-TEST FAILED: fin d'interpolation incorrecte.\n");
        return 1;
    }

    // 3. Test bornes vitesse BLE RMT-P1BT
    if (sony::SonyBleController::clampSpeed(0x00) != 0x10 ||
        sony::SonyBleController::clampSpeed(0xFF) != 0x7F ||
        sony::SonyBleController::clampSpeed(0x30) != 0x30) {
        std::fprintf(stderr, "SELF-TEST FAILED: clampSpeed BLE incorrect.\n");
        return 1;
    }

    // 4. Test echappement XML Wi-Fi + persistance JSON 6 cameras RCP
    if (network::WindowsWifiSwitcher::escapeXml("DIRECT-A&B<1>\"'") != "DIRECT-A&amp;B&lt;1&gt;&quot;&apos;") {
        std::fprintf(stderr, "SELF-TEST FAILED: escapeXml WLAN incorrect.\n");
        return 1;
    }
    {
        std::error_code ec;
        const std::filesystem::path testCfg =
            std::filesystem::temp_directory_path(ec) / "sony_a7r3_rcp_selftest.json";
        auto slots = rcp::RcpCameraManager::makeDefaultSlots();
        slots[0].customName = "Plan Large";
        slots[0].ssid = "DIRECT-TEST1:ILCE-7RM3";
        slots[0].password = "Pass1234";
        slots[5].customName = "Contrechamp";
        slots[5].ssid = "DIRECT-TEST6:ILCE-7RM3";
        slots[5].password = "Pass6789";

        if (!rcp::RcpCameraManager::saveConfigToFile(testCfg, slots, 2)) {
            std::fprintf(stderr, "SELF-TEST FAILED: saveConfigToFile a echoue.\n");
            return 1;
        }
        std::array<rcp::RcpCameraSlot, rcp::kMaxRcpCameras> loaded;
        int loadedActive = -1;
        if (!rcp::RcpCameraManager::loadConfigFromFile(testCfg, loaded, &loadedActive) ||
            loadedActive != 2 ||
            loaded[0].customName != "Plan Large" ||
            loaded[0].ssid != "DIRECT-TEST1:ILCE-7RM3" ||
            loaded[0].password != "Pass1234" ||
            loaded[5].customName != "Contrechamp" ||
            loaded[5].password != "Pass6789") {
            std::filesystem::remove(testCfg, ec);
            std::fprintf(stderr, "SELF-TEST FAILED: loadConfigFromFile roundtrip incorrect.\n");
            return 1;
        }
        std::filesystem::remove(testCfg, ec);
    }

    // 5. Test tri & dedoublonnage Wi-Fi scan (DIRECT-* en tete)
    {
        std::vector<network::ScannedWifiNetwork> nets = {
            {"StudioWifi", 95, false, true, true},
            {"DIRECT-SonyA7R3", 60, false, true, false},
            {"DIRECT-SonyA7R3", 78, false, true, false},
            {"OfficeNet", 88, false, true, false}
        };
        network::WindowsWifiSwitcher::sortAndDeduplicateNetworks(nets);
        if (nets.size() != 3 ||
            nets[0].ssid != "DIRECT-SonyA7R3" ||
            !nets[0].isDirect ||
            nets[0].signalQuality != 78 ||
            nets[1].ssid != "StudioWifi") {
            std::fprintf(stderr, "SELF-TEST FAILED: tri/dedoublonnage scan Wi-Fi incorrect.\n");
            return 1;
        }
    }

    std::printf("SELF-TEST PASSED (LiveviewParser + ZoomInterpolator + BleProtocol + Rcp6CamConfig + WifiScanSort)\n");
    return 0;
}

} // namespace

int main(int argc, char** argv) {
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--self-test") == 0) {
            return runSelfTests();
        }
    }

    glfwSetErrorCallback(glfwErrorCallback);
    if (!glfwInit()) {
        std::fprintf(stderr, "Echec d'initialisation GLFW.\n");
        return 1;
    }

    const char* glslVersion = "#version 330";
    glfwWindowHint(GLFW_CONTEXT_VERSION_MAJOR, 3);
    glfwWindowHint(GLFW_CONTEXT_VERSION_MINOR, 3);
    glfwWindowHint(GLFW_OPENGL_PROFILE, GLFW_OPENGL_CORE_PROFILE);

    GLFWwindow* window = glfwCreateWindow(
        1600,
        920,
        "MIMO_ALPHA - Sony Alpha 7R III (ILCE-7RM3) Studio Controller",
        nullptr,
        nullptr
    );
    if (window == nullptr) {
        std::fprintf(stderr, "Impossible de creer la fenetre OpenGL 3.3.\n");
        glfwTerminate();
        return 1;
    }

    glfwMakeContextCurrent(window);
    glfwSwapInterval(1); // VSync 60 FPS fluide

    // Initialisation Dear ImGui (docking + style broadcast)
    IMGUI_CHECKVERSION();
    ImGui::CreateContext();
    ImGuiIO& io = ImGui::GetIO();
    io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard;
    io.ConfigFlags |= ImGuiConfigFlags_DockingEnable;

    ui::UIController uiController;
    uiController.applyBroadcastTheme();

    ImGui_ImplGlfw_InitForOpenGL(window, true);
    ImGui_ImplOpenGL3_Init(glslVersion);

    // Initialisation Moteur Video OpenGL
    video::VideoEngine videoEngine;
    if (!videoEngine.initialize()) {
        std::fprintf(stderr, "Erreur VideoEngine: %s\n", videoEngine.getLastError().c_str());
        ImGui_ImplOpenGL3_Shutdown();
        ImGui_ImplGlfw_Shutdown();
        ImGui::DestroyContext();
        glfwDestroyWindow(window);
        glfwTerminate();
        return 1;
    }

    // Controleur Sony Wi-Fi : tente la connexion a7R III puis bascule auto en Simulation
    sony::SonyWifiController sonyController;
    rcp::RcpCameraManager rcpManager(&sonyController);
    sonyController.connectAsync("192.168.122.1", 8080, true, false);

    sony::LiveviewFrame activeFrame;
    auto prevFrameTime = std::chrono::steady_clock::now();

    while (!glfwWindowShouldClose(window)) {
        glfwPollEvents();

        const auto now = std::chrono::steady_clock::now();
        const float dtSec = std::chrono::duration<float>(now - prevFrameTime).count();
        prevFrameTime = now;

        // Consomme le double-buffer du flux Liveview (JPEG Wi-Fi ou RGBA Simulation)
        if (sonyController.consumeLatestFrame(activeFrame)) {
            videoEngine.uploadFrame(activeFrame);
        }

        // Rendu du Zoom Numerique Smooth GLSL dans le FBO 16:9
        videoEngine.renderPass(dtSec);

        // Rendu Interface Console Broadcast ImGui
        ImGui_ImplOpenGL3_NewFrame();
        ImGui_ImplGlfw_NewFrame();
        ImGui::NewFrame();

        uiController.render(window, sonyController, videoEngine, rcpManager);

        ImGui::Render();
        int displayW = 0;
        int displayH = 0;
        glfwGetFramebufferSize(window, &displayW, &displayH);
        glViewport(0, 0, displayW, displayH);
        glClearColor(0.06f, 0.07f, 0.09f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        ImGui_ImplOpenGL3_RenderDrawData(ImGui::GetDrawData());

        glfwSwapBuffers(window);
    }

    rcpManager.shutdown();
    sonyController.disconnect();
    videoEngine.shutdown();

    ImGui_ImplOpenGL3_Shutdown();
    ImGui_ImplGlfw_Shutdown();
    ImGui::DestroyContext();

    glfwDestroyWindow(window);
    glfwTerminate();
    return 0;
}
