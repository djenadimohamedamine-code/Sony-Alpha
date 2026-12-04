#!/usr/bin/env python3
"""
Compagnon Bluetooth BLE (bleak) pour Sony Alpha 7R III (ILCE-7RM3)
Protocole Sony RMT-P1BT pour piloter le Clear Image Zoom sans objectif motorise PZ :
  - Service UUID        : 8000FF00-FF00-FFFF-FFFF-FFFFFFFFFFFF
  - Write Char UUID     : 0000FF01-0000-1000-8000-00805F9B34FB (write with response)
  - Push-In (Zoom +)    : 02 45 XX (XX = 0x10..0x7F) | Stop : 02 44 00
  - Pull-Out (Zoom -)   : 02 47 XX (XX = 0x10..0x7F) | Stop : 02 46 00
"""

import argparse
import asyncio
from bleak import BleakClient, BleakScanner

SONY_SERVICE_UUID = "8000FF00-FF00-FFFF-FFFF-FFFFFFFFFFFF"
SONY_WRITE_CHAR_UUID = "0000FF01-0000-1000-8000-00805F9B34FB"


def clamp_speed(value: int) -> int:
    return max(0x10, min(0x7F, value))


def is_sony_camera(device, adv_data) -> bool:
    name = (device.name or getattr(adv_data, "local_name", None) or "").upper()
    if any(tag in name for tag in ("ILCE-7RM3", "ILCE", "SONY", "A7R")):
        return True
    uuids = [u.upper() for u in (getattr(adv_data, "service_uuids", None) or [])]
    if SONY_SERVICE_UUID in uuids:
        return True
    mfg = getattr(adv_data, "manufacturer_data", None) or {}
    return 0x012D in mfg  # Sony Corporation Company ID


async def find_sony_camera(timeout: float = 8.0):
    print(f"Scan BLE ({timeout:.1f}s) pour Sony ILCE-7RM3...")
    devices = await BleakScanner.discover(timeout=timeout, return_adv=True)
    for _, (dev, adv) in devices.items():
        if is_sony_camera(dev, adv):
            print(f"Trouvee : {dev.name or 'Sony Camera'} [{dev.address}]")
            return dev
    return None


async def run_zoom_sequence(direction: str, duration: float, speed: int) -> None:
    dev = await find_sony_camera()
    if dev is None:
        raise RuntimeError("Aucune camera Sony ILCE-7RM3 detectee en BLE.")

    clamped_speed = clamp_speed(speed)
    if direction == "in":
        start_cmd = bytes([0x02, 0x45, clamped_speed])
        stop_cmd = bytes([0x02, 0x44, 0x00])
    else:
        start_cmd = bytes([0x02, 0x47, clamped_speed])
        stop_cmd = bytes([0x02, 0x46, 0x00])

    async with BleakClient(dev) as client:
        print(f"BLE connecte a {dev.address}. Envoi {start_cmd.hex(' ').upper()} pendant {duration:.1f}s...")
        await client.write_gatt_char(SONY_WRITE_CHAR_UUID, start_cmd, response=True)
        try:
            await asyncio.sleep(max(0.1, duration))
        finally:
            print(f"Arret zoom : {stop_cmd.hex(' ').upper()}")
            await client.write_gatt_char(SONY_WRITE_CHAR_UUID, stop_cmd, response=True)


def main() -> None:
    parser = argparse.ArgumentParser(description="Sony ILCE-7RM3 BLE Zoom (RMT-P1BT)")
    parser.add_argument("direction", choices=["in", "out"], help="Direction: in (Push-In) ou out (Pull-Out)")
    parser.add_argument("--duration", type=float, default=3.0, help="Duree en secondes (defaut: 3.0)")
    parser.add_argument(
        "--speed",
        type=lambda x: int(x, 0),
        default=0x30,
        help="Vitesse hex/dec entre 0x10 (lent) et 0x7F (rapide), defaut 0x30",
    )
    args = parser.parse_args()
    asyncio.run(run_zoom_sequence(args.direction, args.duration, args.speed))


if __name__ == "__main__":
    main()
