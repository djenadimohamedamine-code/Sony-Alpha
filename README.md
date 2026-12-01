# SonyA7R3_Control

Application desktop Windows haute performance (C++20 / OpenGL 3.3 / Dear ImGui) pour piloter une caméra **Sony Alpha 7R III (ILCE-7RM3)** en production studio **1080p Clean HDMI**, via **Wi-Fi natif** (Camera Remote API JSON-RPC + flux binaire Liveview MJPEG).

## Fonctionnalités principales

- **Découverte SSDP & Wi-Fi natif** (`239.255.255.250:1900`, `urn:schemas-sony-com:service:ScalarWebAPI:1`) + connexion directe (`192.168.122.1:8080` ou `:10000`) avec reconnexion automatique.
- **Parser Liveview Sony binaire temps réel** : lecture synchrone du Common Header (8 octets, `0xFF 0x01`) et du Payload Header (128 octets, `$5hy`, taille JPEG 3 octets Big-Endian + padding) avec resynchronisation automatique et double-buffering thread-safe.
- **Contrôle fin du Clear Image Zoom (1.0x -> 2.0x)** sur la sortie Clean HDMI 1080p :
  - Boutons maintenus (`start` / `stop`), micro-pas (`1shot`),
  - Séquenceur programmable de travelling / Push-In / Pull-Out fluide (balayage continu ou train d'impulsions modulées de 1.0s à 10.0s, arrêt instantané).
- **Moteur vidéo OpenGL 3.3 + Shader GLSL** :
  - Décodage JPEG GPU via `stb_image`,
  - Zoom numérique fluide par courbes de Bézier (`Linear`, `Ease-In`, `Ease-Out`, `Ease-In-Out`), pivot cliquable `(X, Y)` et presets (*Slow Push-In*, *Punch-In*, *Ken Burns*, *Reset 1.0x*).
- **Console Broadcast Dear ImGui** :
  - Repères Safe Action (90%), Safe Title (80%), règle des tiers, croix centrale, barre de zoom caméra 0–100 %, Touch AF cliquable, contrôle ISO / Ouverture / Vitesse et bouton `REC`.
- **Mode Simulation / Caméra Virtuelle automatique** : s'active immédiatement si aucune Sony a7R III n'est détectée en Wi-Fi, simulant flux vidéo 16:9, barre de zoom 0–100 % et réponses JSON-RPC.

## Compilation (Windows - MinGW ou MSVC)

```powershell
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --config Release -j
```

L'exécutable est généré dans `build/SonyA7R3_Control.exe` (ou `build/Release/SonyA7R3_Control.exe` sous MSVC).
