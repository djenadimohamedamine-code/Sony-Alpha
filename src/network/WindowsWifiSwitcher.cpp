#include "network/WindowsWifiSwitcher.hpp"

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <wlanapi.h>
#endif

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstring>
#include <thread>

namespace network {

namespace {

#ifdef _WIN32

struct WlanClientHandleGuard {
    HANDLE handle = nullptr;
    ~WlanClientHandleGuard() {
        if (handle != nullptr) {
            WlanCloseHandle(handle, nullptr);
        }
    }
};

template <typename T>
struct WlanMemoryGuard {
    T* ptr = nullptr;
    ~WlanMemoryGuard() {
        if (ptr != nullptr) {
            WlanFreeMemory(ptr);
        }
    }
};

std::wstring utf8ToWide(const std::string& utf8) {
    if (utf8.empty()) {
        return {};
    }
    const int needed = MultiByteToWideChar(
        CP_UTF8,
        0,
        utf8.data(),
        static_cast<int>(utf8.size()),
        nullptr,
        0
    );
    if (needed <= 0) {
        return {};
    }
    std::wstring out(static_cast<size_t>(needed), L'\0');
    MultiByteToWideChar(
        CP_UTF8,
        0,
        utf8.data(),
        static_cast<int>(utf8.size()),
        out.data(),
        needed
    );
    return out;
}

std::string buildWpa2ProfileXml(const std::string& ssid, const std::string& password) {
    const std::string safeSsid = WindowsWifiSwitcher::escapeXml(ssid);
    const std::string safePass = WindowsWifiSwitcher::escapeXml(password);

    return
        "<?xml version=\"1.0\"?>\n"
        "<WLANProfile xmlns=\"http://www.microsoft.com/networking/WLAN/profile/v1\">\n"
        "    <name>" + safeSsid + "</name>\n"
        "    <SSIDConfig>\n"
        "        <SSID>\n"
        "            <name>" + safeSsid + "</name>\n"
        "        </SSID>\n"
        "        <nonBroadcast>false</nonBroadcast>\n"
        "    </SSIDConfig>\n"
        "    <connectionType>ESS</connectionType>\n"
        "    <connectionMode>manual</connectionMode>\n"
        "    <MSM>\n"
        "        <security>\n"
        "            <authEncryption>\n"
        "                <authentication>WPA2PSK</authentication>\n"
        "                <encryption>AES</encryption>\n"
        "                <useOneX>false</useOneX>\n"
        "            </authEncryption>\n"
        "            <sharedKey>\n"
        "                <keyType>passPhrase</keyType>\n"
        "                <protected>false</protected>\n"
        "                <keyMaterial>" + safePass + "</keyMaterial>\n"
        "            </sharedKey>\n"
        "        </security>\n"
        "    </MSM>\n"
        "</WLANProfile>\n";
}

bool selectWifiInterface(
    HANDLE hClient,
    GUID& outGuid,
    std::string& outErr
) {
    PWLAN_INTERFACE_INFO_LIST rawList = nullptr;
    const DWORD rc = WlanEnumInterfaces(hClient, nullptr, &rawList);
    WlanMemoryGuard<WLAN_INTERFACE_INFO_LIST> listGuard{rawList};

    if (rc != ERROR_SUCCESS || rawList == nullptr || rawList->dwNumberOfItems == 0) {
        outErr = "Aucune carte Wi-Fi Windows active detectee (code " + std::to_string(rc) + ").";
        return false;
    }

    // Ignore totalement les interfaces non-Wi-Fi : WlanEnumInterfaces ne renvoie
    // que les cartes sans fil 802.11, l'Ethernet du PC reste intact.
    for (DWORD i = 0; i < rawList->dwNumberOfItems; ++i) {
        const auto& info = rawList->InterfaceInfo[i];
        if (info.isState == wlan_interface_state_connected ||
            info.isState == wlan_interface_state_disconnected) {
            outGuid = info.InterfaceGuid;
            return true;
        }
    }

    outGuid = rawList->InterfaceInfo[0].InterfaceGuid;
    return true;
}

bool queryInterfaceSsid(
    HANDLE hClient,
    const GUID& ifaceGuid,
    bool& outConnected,
    std::string& outSsid
) {
    outConnected = false;
    outSsid.clear();

    DWORD dataSize = 0;
    PWLAN_CONNECTION_ATTRIBUTES rawAttrs = nullptr;
    WLAN_OPCODE_VALUE_TYPE opcodeType = wlan_opcode_value_type_invalid;

    const DWORD rc = WlanQueryInterface(
        hClient,
        &ifaceGuid,
        wlan_intf_opcode_current_connection,
        nullptr,
        &dataSize,
        reinterpret_cast<PVOID*>(&rawAttrs),
        &opcodeType
    );
    WlanMemoryGuard<WLAN_CONNECTION_ATTRIBUTES> attrsGuard{rawAttrs};

    if (rc != ERROR_SUCCESS || rawAttrs == nullptr) {
        return false;
    }

    outConnected = (rawAttrs->isState == wlan_interface_state_connected);
    const DOT11_SSID& dot11 = rawAttrs->wlanAssociationAttributes.dot11Ssid;
    if (dot11.uSSIDLength > 0 && dot11.uSSIDLength <= DOT11_SSID_MAX_LENGTH) {
        outSsid.assign(
            reinterpret_cast<const char*>(dot11.ucSSID),
            static_cast<size_t>(dot11.uSSIDLength)
        );
    }
    return true;
}

bool probeTcpPortOnce(const std::string& host, int port, int timeoutMs) {
    if (host.empty() || port <= 0 || port > 65535) {
        return false;
    }

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<u_short>(port));
    if (inet_pton(AF_INET, host.c_str(), &addr.sin_addr) != 1) {
        return false;
    }

    SOCKET sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (sock == INVALID_SOCKET) {
        return false;
    }

    u_long nonBlocking = 1;
    ioctlsocket(sock, FIONBIO, &nonBlocking);

    const int connRc = connect(sock, reinterpret_cast<const sockaddr*>(&addr), sizeof(addr));
    bool reachable = false;
    if (connRc == 0) {
        reachable = true;
    } else if (WSAGetLastError() == WSAEWOULDBLOCK) {
        WSAPOLLFD pfd{};
        pfd.fd = sock;
        pfd.events = POLLWRNORM;
        const int pollRc = WSAPoll(&pfd, 1, timeoutMs);
        if (pollRc > 0 && (pfd.revents & POLLWRNORM) != 0 && (pfd.revents & (POLLERR | POLLHUP)) == 0) {
            int soErr = 0;
            int optLen = sizeof(soErr);
            if (getsockopt(sock, SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&soErr), &optLen) == 0 &&
                soErr == 0) {
                reachable = true;
            }
        }
    }

    closesocket(sock);
    return reachable;
}

#endif // _WIN32

} // namespace

std::string WindowsWifiSwitcher::escapeXml(const std::string& input) {
    std::string out;
    out.reserve(input.size() + 8);
    for (const char ch : input) {
        switch (ch) {
            case '&':  out += "&amp;";  break;
            case '<':  out += "&lt;";   break;
            case '>':  out += "&gt;";   break;
            case '"':  out += "&quot;"; break;
            case '\'': out += "&apos;"; break;
            default:   out += ch;       break;
        }
    }
    return out;
}

bool WindowsWifiSwitcher::isDirectSsid(const std::string& ssid) {
    constexpr const char* kPrefix = "DIRECT-";
    constexpr size_t kLen = 7;
    if (ssid.size() < kLen) {
        return false;
    }
    for (size_t i = 0; i < kLen; ++i) {
        const unsigned char a = static_cast<unsigned char>(ssid[i]);
        const unsigned char b = static_cast<unsigned char>(kPrefix[i]);
        if (std::toupper(a) != std::toupper(b)) {
            return false;
        }
    }
    return true;
}

void WindowsWifiSwitcher::sortAndDeduplicateNetworks(std::vector<ScannedWifiNetwork>& networks) {
    std::vector<ScannedWifiNetwork> uniqueList;
    uniqueList.reserve(networks.size());

    for (auto& net : networks) {
        if (net.ssid.empty()) {
            continue;
        }
        net.isDirect = isDirectSsid(net.ssid);
        auto it = std::find_if(uniqueList.begin(), uniqueList.end(), [&](const ScannedWifiNetwork& existing) {
            return existing.ssid == net.ssid;
        });
        if (it == uniqueList.end()) {
            uniqueList.push_back(std::move(net));
        } else {
            it->signalQuality = std::max(it->signalQuality, net.signalQuality);
            it->isConnected = it->isConnected || net.isConnected;
            it->isSecured = it->isSecured || net.isSecured;
        }
    }

    std::sort(uniqueList.begin(), uniqueList.end(), [](const ScannedWifiNetwork& a, const ScannedWifiNetwork& b) {
        if (a.isDirect != b.isDirect) {
            return a.isDirect;
        }
        if (a.isConnected != b.isConnected) {
            return a.isConnected;
        }
        if (a.signalQuality != b.signalQuality) {
            return a.signalQuality > b.signalQuality;
        }
        return a.ssid < b.ssid;
    });

    networks = std::move(uniqueList);
}

WifiScanResult WindowsWifiSwitcher::scanAvailableNetworks() {
    WifiScanResult result;

#ifndef _WIN32
    result.statusMessage = "Scan Wi-Fi natif disponible uniquement sous Windows.";
    return result;
#else
    DWORD negotiatedVersion = 0;
    WlanClientHandleGuard client;
    const DWORD openRc = WlanOpenHandle(2, nullptr, &negotiatedVersion, &client.handle);
    if (openRc != ERROR_SUCCESS || client.handle == nullptr) {
        result.statusMessage = "WlanOpenHandle echoue (code " + std::to_string(openRc) + ").";
        return result;
    }

    GUID ifaceGuid{};
    std::string ifaceErr;
    if (!selectWifiInterface(client.handle, ifaceGuid, ifaceErr)) {
        result.statusMessage = ifaceErr;
        return result;
    }

    // Declenche un balayage 802.11 et laisse un bref delai pour recevoir les balises DIRECT-*
    WlanScan(client.handle, &ifaceGuid, nullptr, nullptr, nullptr);
    std::this_thread::sleep_for(std::chrono::milliseconds(900));

    PWLAN_AVAILABLE_NETWORK_LIST rawList = nullptr;
    const DWORD listRc = WlanGetAvailableNetworkList(
        client.handle,
        &ifaceGuid,
        0,
        nullptr,
        &rawList
    );
    WlanMemoryGuard<WLAN_AVAILABLE_NETWORK_LIST> listGuard{rawList};

    if (listRc != ERROR_SUCCESS || rawList == nullptr) {
        result.statusMessage = "WlanGetAvailableNetworkList echoue (code " + std::to_string(listRc) + ").";
        return result;
    }

    for (DWORD i = 0; i < rawList->dwNumberOfItems; ++i) {
        const WLAN_AVAILABLE_NETWORK& item = rawList->Network[i];
        const ULONG len = item.dot11Ssid.uSSIDLength;
        if (len == 0 || len > DOT11_SSID_MAX_LENGTH) {
            continue;
        }

        ScannedWifiNetwork entry;
        entry.ssid.assign(reinterpret_cast<const char*>(item.dot11Ssid.ucSSID), static_cast<size_t>(len));
        entry.signalQuality = static_cast<int>(std::clamp<ULONG>(item.wlanSignalQuality, 0u, 100u));
        entry.isDirect = isDirectSsid(entry.ssid);
        entry.isSecured = (item.bSecurityEnabled != FALSE);
        entry.isConnected = ((item.dwFlags & WLAN_AVAILABLE_NETWORK_CONNECTED) != 0);
        result.networks.push_back(std::move(entry));
    }

    sortAndDeduplicateNetworks(result.networks);

    size_t directCount = 0;
    for (const auto& n : result.networks) {
        if (n.isDirect) {
            ++directCount;
        }
    }

    result.ok = true;
    result.statusMessage =
        std::to_string(result.networks.size()) + " reseau(x) Wi-Fi detecte(s) (" +
        std::to_string(directCount) + " DIRECT-*).";
    return result;
#endif
}

std::string WindowsWifiSwitcher::getCurrentConnectedSsid() {
#ifndef _WIN32
    return {};
#else
    DWORD negotiatedVersion = 0;
    WlanClientHandleGuard client;
    if (WlanOpenHandle(2, nullptr, &negotiatedVersion, &client.handle) != ERROR_SUCCESS) {
        return {};
    }

    GUID ifaceGuid{};
    std::string unusedErr;
    if (!selectWifiInterface(client.handle, ifaceGuid, unusedErr)) {
        return {};
    }

    bool connected = false;
    std::string ssid;
    if (queryInterfaceSsid(client.handle, ifaceGuid, connected, ssid) && connected) {
        return ssid;
    }
    return {};
#endif
}

bool WindowsWifiSwitcher::waitForTcpReachable(
    const std::string& host,
    int primaryPort,
    int timeoutMs,
    const CancelCheck& shouldCancel
) {
#ifndef _WIN32
    (void)host;
    (void)primaryPort;
    (void)timeoutMs;
    (void)shouldCancel;
    return false;
#else
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    while (std::chrono::steady_clock::now() < deadline) {
        if (shouldCancel && shouldCancel()) {
            return false;
        }
        if (probeTcpPortOnce(host, primaryPort, 250)) {
            return true;
        }
        if (primaryPort != 10000 && probeTcpPortOnce(host, 10000, 200)) {
            return true;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(180));
    }
    return false;
#endif
}

WifiSwitchResult WindowsWifiSwitcher::connectAndWaitForCamera(
    const std::string& ssid,
    const std::string& password,
    const std::string& cameraIp,
    int cameraPort,
    const CancelCheck& shouldCancel,
    const ProgressCallback& onProgress
) {
    WifiSwitchResult result;

#ifndef _WIN32
    (void)ssid;
    (void)password;
    (void)cameraIp;
    (void)cameraPort;
    (void)shouldCancel;
    (void)onProgress;
    result.statusMessage = "Basculement Wi-Fi natif disponible uniquement sous Windows.";
    return result;
#else
    if (ssid.empty()) {
        result.statusMessage = "SSID Wi-Fi vide.";
        return result;
    }

    DWORD negotiatedVersion = 0;
    WlanClientHandleGuard client;
    const DWORD openRc = WlanOpenHandle(2, nullptr, &negotiatedVersion, &client.handle);
    if (openRc != ERROR_SUCCESS || client.handle == nullptr) {
        result.statusMessage = "WlanOpenHandle echoue (code " + std::to_string(openRc) + ").";
        return result;
    }

    GUID ifaceGuid{};
    std::string ifaceErr;
    if (!selectWifiInterface(client.handle, ifaceGuid, ifaceErr)) {
        result.statusMessage = ifaceErr;
        return result;
    }

    // Si le PC est deja connecte au bon SSID Sony, pas de coupure Wi-Fi inutile
    bool alreadyConnected = false;
    std::string activeSsid;
    if (queryInterfaceSsid(client.handle, ifaceGuid, alreadyConnected, activeSsid) &&
        alreadyConnected && activeSsid == ssid) {
        if (onProgress) {
            onProgress("Wi-Fi deja associe a " + ssid + ", verification IP " + cameraIp + "...");
        }
        if (waitForTcpReachable(cameraIp, cameraPort, 3000, shouldCancel)) {
            result.ok = true;
            result.connectedSsid = ssid;
            result.statusMessage = "Wi-Fi connecte (" + ssid + ")";
            return result;
        }
    }

    if (shouldCancel && shouldCancel()) {
        result.statusMessage = "Basculement annule.";
        return result;
    }

    const std::wstring ssidWide = utf8ToWide(ssid);
    if (ssidWide.empty()) {
        result.statusMessage = "SSID invalide.";
        return result;
    }

    // Creation/mise a jour du profil WPA2-PSK (AES) si mot de passe renseigne
    if (!password.empty()) {
        if (onProgress) {
            onProgress("Enregistrement profil Wi-Fi pour " + ssid + "...");
        }
        const std::string xmlUtf8 = buildWpa2ProfileXml(ssid, password);
        const std::wstring xmlWide = utf8ToWide(xmlUtf8);
        DWORD reasonCode = 0;
        const DWORD profRc = WlanSetProfile(
            client.handle,
            &ifaceGuid,
            0,
            xmlWide.c_str(),
            nullptr,
            TRUE,
            nullptr,
            &reasonCode
        );
        if (profRc != ERROR_SUCCESS) {
            result.statusMessage = "WlanSetProfile echoue (rc=" + std::to_string(profRc) +
                                   ", reason=" + std::to_string(reasonCode) + ").";
            return result;
        }
    }

    // Declenche un scan rapide pour rafraichir les SSID DIRECT-* recents
    WlanScan(client.handle, &ifaceGuid, nullptr, nullptr, nullptr);

    if (onProgress) {
        onProgress("Connexion Wi-Fi vers " + ssid + "...");
    }

    DOT11_SSID dot11Ssid{};
    const size_t copyLen = std::min<size_t>(ssid.size(), DOT11_SSID_MAX_LENGTH);
    dot11Ssid.uSSIDLength = static_cast<ULONG>(copyLen);
    std::memcpy(dot11Ssid.ucSSID, ssid.data(), copyLen);

    WLAN_CONNECTION_PARAMETERS connParams{};
    connParams.wlanConnectionMode = wlan_connection_mode_profile;
    connParams.strProfile = ssidWide.c_str();
    connParams.pDot11Ssid = &dot11Ssid;
    connParams.pDesiredBssidList = nullptr;
    connParams.dot11BssType = dot11_BSS_type_infrastructure;
    connParams.dwFlags = 0;

    const DWORD connRc = WlanConnect(client.handle, &ifaceGuid, &connParams, nullptr);
    if (connRc != ERROR_SUCCESS) {
        if (connRc == ERROR_NOT_FOUND && password.empty()) {
            result.statusMessage = "Profil Wi-Fi absent pour " + ssid + " (saisissez le mot de passe).";
        } else {
            result.statusMessage = "WlanConnect echoue pour " + ssid + " (code " + std::to_string(connRc) + ").";
        }
        return result;
    }

    // Attente de l'association 802.11 au SSID cible (max 12 s)
    bool associated = false;
    const auto wifiDeadline = std::chrono::steady_clock::now() + std::chrono::seconds(12);
    while (std::chrono::steady_clock::now() < wifiDeadline) {
        if (shouldCancel && shouldCancel()) {
            result.statusMessage = "Basculement Wi-Fi annule.";
            return result;
        }
        bool isConn = false;
        std::string curSsid;
        if (queryInterfaceSsid(client.handle, ifaceGuid, isConn, curSsid) &&
            isConn && curSsid == ssid) {
            associated = true;
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(180));
    }

    if (!associated) {
        result.statusMessage = "Delai depasse en attendant le Wi-Fi " + ssid + " (camera allumee ?).";
        return result;
    }

    if (onProgress) {
        onProgress("Wi-Fi associe (" + ssid + "), attente DHCP & " + cameraIp + "...");
    }

    // Attente que le bail DHCP Windows attribue 192.168.122.x et que la camera reponde
    if (!waitForTcpReachable(cameraIp, cameraPort, 7000, shouldCancel)) {
        if (shouldCancel && shouldCancel()) {
            result.statusMessage = "Basculement annule.";
            return result;
        }
        // On laisse quand meme SonyWifiController tenter SSDP / fallback ports
        result.ok = true;
        result.connectedSsid = ssid;
        result.statusMessage = "Wi-Fi associe (" + ssid + "), tentative decouverte SSDP...";
        return result;
    }

    result.ok = true;
    result.connectedSsid = ssid;
    result.statusMessage = "Wi-Fi pret (" + ssid + " -> " + cameraIp + ")";
    return result;
#endif
}

} // namespace network
