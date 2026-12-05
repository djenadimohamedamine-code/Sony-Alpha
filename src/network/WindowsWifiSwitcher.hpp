#pragma once

#include <functional>
#include <string>
#include <vector>

namespace network {

struct ScannedWifiNetwork {
    std::string ssid;
    int signalQuality = 0; // 0..100
    bool isDirect = false; // true si prefixe DIRECT- (Sony Alpha)
    bool isSecured = true;
    bool isConnected = false;
};

struct WifiScanResult {
    bool ok = false;
    std::string statusMessage;
    std::vector<ScannedWifiNetwork> networks;
};

struct WifiSwitchResult {
    bool ok = false;
    std::string statusMessage;
    std::string connectedSsid;
};

/**
 * @brief Bascule et scanne uniquement l'adaptateur Wi-Fi Windows via WLAN Native API
 *        (WlanOpenHandle / WlanScan / WlanGetAvailableNetworkList / WlanSetProfile / WlanConnect)
 *        sans toucher aux interfaces Ethernet du PC.
 */
class WindowsWifiSwitcher {
public:
    using CancelCheck = std::function<bool()>;
    using ProgressCallback = std::function<void(const std::string&)>;

    /**
     * @brief Indique si le SSID commence par "DIRECT-" (insensible a la casse).
     */
    static bool isDirectSsid(const std::string& ssid);

    /**
     * @brief Dedoublonne les SSID et place les reseaux DIRECT-* en haut de la liste.
     */
    static void sortAndDeduplicateNetworks(std::vector<ScannedWifiNetwork>& networks);

    /**
     * @brief Declenche WlanScan puis lit WlanGetAvailableNetworkList sur la carte Wi-Fi Windows.
     */
    static WifiScanResult scanAvailableNetworks();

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
