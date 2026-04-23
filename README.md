# TOU Battery Arbitrage Controller

**Patent Pending** — US Provisional Application #64/046,890

An adaptive battery management system that converts a portable power station and a commodity smart plug into an intelligent time-of-use (TOU) energy arbitrage controller.

## What It Does

- Runs your appliances on battery power **all the time** (battery-first philosophy)
- Connects to grid **only** during off-peak hours to recharge
- **Never** draws grid power during expensive peak rate windows
- **Learns** your actual charge and drain rates from real operational data
- Calculates the **point of no return** — the latest moment charging must start to reach 100% before peak
- Adapts automatically when you change charge speed, add appliances, or battery ages

## How It Works

```
                    SMART PLUG (actuator)
                         |
WALL OUTLET ---[smart plug]--- POWER STATION AC INPUT
                                    |
                              POWER STATION AC OUTPUT --- APPLIANCES
                                    |
                              [cloud API/MQTT] --- CONTROLLER SOFTWARE
```

The controller runs on a cron schedule (every 10-15 minutes) and makes one decision each run: **plug ON** (grid charges battery) or **plug OFF** (battery powers appliances). Five priority modes:

1. **Peak Lockout** — plug OFF during TOU peak hours (emergency override if SOC critically low)
2. **Pre-Peak Charge** — plug ON when point-of-no-return reached (must charge now to hit 100% before peak)
3. **Safety Charge** — plug ON if SOC drops below floor on weekends/holidays
4. **Target Reached** — plug OFF when battery hits charge target
5. **Hysteresis Hold** — maintain current state to prevent rapid cycling

## Hardware Requirements

| Component | Examples | Cost |
|---|---|---|
| Portable power station | Anker Solix C1000, EcoFlow Delta, Bluetti AC, Jackery Explorer | Already own or $300-800 |
| Smart plug (WiFi, local API) | KAUF (ESPHome), Tasmota, TP-Link Kasa, Shelly | $10-15 |
| Computing device | Any Linux box, Raspberry Pi, home server | Already own |

**Total additional cost: one smart plug.** That's it.

## Quick Start

```bash
# Clone
git clone https://github.com/YOUR_USERNAME/tou-battery-arbitrage.git
cd tou-battery-arbitrage

# Configure
cp .env.example .env
# Edit .env with your plug IP, credentials, battery capacity, etc.

# Edit holidays.txt for your utility's holiday schedule

# Test
chmod +x tou-controller.sh
./tou-controller.sh status

# Install cron (every 10 minutes)
crontab -e
# Add: */10 * * * * /path/to/tou-controller.sh
```

## Real-Time SOC (Optional but Recommended)

For Anker Solix power stations, the included `get_soc.py` fetches real-time battery percentage via MQTT:

```bash
# Set up Python venv
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt

# Configure Anker credentials in .env
# ANKERUSER=your_email
# ANKERPASSWORD=your_password
# DEVICE_SN=your_device_serial

# Test
python3 get_soc.py
# Should output: 85 (or whatever your current SOC is)
```

**Other battery brands:** Replace `get_soc.py` with any script that outputs an integer 0-100 to stdout. The controller is hardware-agnostic.

Without real-time SOC, the controller falls back to time-based estimation using your configured draw rate.

## Commands

```bash
./tou-controller.sh status    # Current state, SOC, learned rates, next peak
./tou-controller.sh rates     # Learned drain/charge rates, recent observations
./tou-controller.sh on        # Manual override: force plug ON
./tou-controller.sh off       # Manual override: force plug OFF
```

Example status output:
```
Plug: OFF | SOC: 72% (real) | drain: 11.1%/hr charge: 47.3%/hr | next peak in 3.2h
```

## Configuration

All configuration lives in `.env`. Key parameters:

| Parameter | Description | Default |
|---|---|---|
| `PLUG_IP` | Smart plug IP address | (required) |
| `PLUG_AUTH` | Smart plug credentials | (required) |
| `CAPACITY_WH` | Battery capacity in watt-hours | 1056 |
| `AVG_DRAW_W` | Average appliance draw in watts | 170 |
| `SOC_FLOOR` | Emergency charge threshold (%) | 20 |
| `CHARGE_TARGET` | Stop charging at this SOC (%) | 95 |
| `PREPEAK_BUFFER_HRS` | Safety margin for pre-peak calc | 1 |
| `TZ` | Timezone for TOU schedule | America/Phoenix |

See `.env.example` for the complete list.

## Adaptive Learning

The controller records a SOC observation every run and computes rolling average charge and drain rates. These learned rates replace the defaults within 2-3 cycles and automatically adjust to:

- Changes in charge speed settings
- Adding or removing appliances
- Battery aging
- Temperature effects on charging efficiency

No manual tuning required after initial setup.

## Dependencies

- **bash**, **bc**, **curl** — standard Linux tools
- **cron** — for scheduling
- **Python 3.8+** — only if using real-time SOC (Anker module)
- **Smart plug with local API** — ESPHome, Tasmota, or similar

## License

Apache License 2.0 — See [LICENSE](LICENSE)

## Patent Notice

This software implements methods described in US Provisional Patent Application #64/046,890, "Adaptive Battery Management System for Time-of-Use Energy Arbitrage Using Portable Power Stations and Commodity Smart Plugs," filed April 22, 2026. Patent Pending.
