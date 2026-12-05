#pragma once

#include <functional>
#include <string>

namespace network {

struct WifiSwitchResult {
    bool ok = false;
    std::string statusMessage;
    std::string connectedSsid;
};

/**
 * @brief Bascule uniquement l'adaptateur Wi-Fi Windows via WLAN Native API
 *        (WlanOpenHandle / WlanSetProfile / WlanConnect) sans toucher aux
 *        interfaces Ethernet du PC.
 */
class WindowsWifiSwitcher {
public:
    using CancelCheck = std::function<bool()>;
    using ProgressCallback = std::function<void(const std::string&)>;

    /**
     * @brief Retourne le SSID actuellement associe sur la premiere carte Wi-Fi active,
     *        ou chaine vide si aucune connexion Wi-Fi n'est etablie.
     */
    static std::string getCurrentConnectedSsid();

    /**
     * @brief Echappe les caracteres speciaux XML pour generer un profil WLAN valide.
     */
    static std::string escapeXml(const std::string& input);

    /**
     * @brief Bascule la carte Wi-Fi sur ssid (en creant/mettant a jour le profil
     *        WPA2-PSK si password est non vide), puis attend l'association et
     *        l'accessibilite TCP de la camera (cameraIp:cameraPort ou :10000).
     */
    static WifiSwitchResult connectAndWaitForCamera(
        const std::string& ssid,
        const std::string& password,
        const std::string& cameraIp,
        int cameraPort,
        const CancelCheck& shouldCancel,
        const ProgressCallback& onProgress
    );

private:
    static bool waitForTcpReachable(
        const std::string& host,
        int primaryPort,
        int timeoutMs,
        const CancelCheck& shouldCancel
    );
};

} // namespace network
