#!/usr/bin/env python3
"""Fetch battery SOC from Anker Solix C1000 via MQTT.

Outputs just the SOC integer to stdout. Exit 1 if fetch fails.
Caches result for 5 minutes to avoid hammering the API.

This is the Anker-specific SOC module. For other battery brands,
replace this script with one that outputs an integer 0-100 to stdout.

Patent Pending: US Provisional Application #64/046,890
"""
import asyncio
import os
import sys
import json
import time
import logging

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from dotenv import load_dotenv
from aiohttp import ClientSession

# Load .env from script directory or parent
for env_path in [
    os.path.join(os.path.dirname(os.path.abspath(__file__)), ".env"),
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".env"),
]:
    if os.path.exists(env_path):
        load_dotenv(env_path)
        break

# Try to import anker-solix-api
try:
    from api import api
except ImportError:
    try:
        from anker_solix_api import api
    except ImportError:
        print("ERROR: anker-solix-api not installed. See README.", file=sys.stderr)
        sys.exit(1)

DATA_DIR = os.environ.get("DATA_DIR", os.path.join(os.path.dirname(os.path.abspath(__file__)), "data"))
CACHE_FILE = os.path.join(DATA_DIR, "anker-soc-cache.json")
CACHE_MAX_AGE = 300  # 5 minutes

DEVICE_SN = os.environ.get("DEVICE_SN", "")
DEVICE_PN = os.environ.get("DEVICE_PN", "A1761")


def read_cache():
    try:
        with open(CACHE_FILE) as f:
            data = json.load(f)
        if time.time() - data.get("ts", 0) < CACHE_MAX_AGE:
            return data.get("soc")
    except Exception:
        pass
    return None


def write_cache(soc):
    try:
        os.makedirs(os.path.dirname(CACHE_FILE), exist_ok=True)
        with open(CACHE_FILE, "w") as f:
            json.dump({"soc": soc, "ts": time.time()}, f)
    except Exception:
        pass


async def main():
    cached = read_cache()
    if cached is not None:
        print(cached)
        return

    user = os.getenv("ANKERUSER")
    pwd = os.getenv("ANKERPASSWORD")
    if not user or not pwd:
        print("ERROR: ANKERUSER and ANKERPASSWORD required in .env", file=sys.stderr)
        sys.exit(1)

    if not DEVICE_SN:
        print("ERROR: DEVICE_SN required in .env", file=sys.stderr)
        sys.exit(1)

    logger = logging.getLogger("anker_solix")
    logger.setLevel(logging.WARNING)

    async with ClientSession() as ws:
        myapi = api.AnkerSolixApi(
            email=user, password=pwd, countryId="US",
            websession=ws, logger=logger)
        await myapi.async_authenticate()
        await myapi.update_sites()
        await myapi.update_device_details()

        mqtt = await myapi.startMqttSession()
        if not mqtt or not mqtt.is_connected():
            sys.exit(1)

        # Manual subscription for standalone C1000
        app = mqtt.mqtt_info.get("app_name", "anker_power")
        mqtt.subscribe(f"dt/{app}/{DEVICE_PN}/{DEVICE_SN}/#")

        # Request status
        dev = myapi.devices.get(DEVICE_SN, {})
        mqtt.status_request(deviceDict=dev)

        # Wait for SOC (check every 2s, max 20s)
        for _ in range(10):
            await asyncio.sleep(2)
            dev = myapi.devices.get(DEVICE_SN, {})
            mqtt_data = dev.get("mqtt_data", {})
            soc = mqtt_data.get("battery_soc") or mqtt_data.get("main_battery_soc")
            if soc is not None:
                soc_int = int(float(soc))
                write_cache(soc_int)
                print(soc_int)
                myapi.stopMqttSession()
                return

        myapi.stopMqttSession()
        sys.exit(1)


if __name__ == "__main__":
    asyncio.run(main())
