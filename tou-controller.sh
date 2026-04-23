#!/bin/bash
# TOU Battery Arbitrage Controller — Battery-First + Adaptive Learning
# Patent Pending: US Provisional Application #64/046,890
#
# Philosophy: Battery powers appliances ALL the time.
#             Grid only charges when SOC drops low, and NEVER during peak.
#             Learns real charge/drain rates. Pre-charges to 100% before peak.
#
# TOU windows (grid charging forbidden):
#   Summer: Peak 2pm-8pm weekdays (configurable)
#   Winter: Peak 5am-9am & 5pm-9pm weekdays (configurable)
#   No peak on weekends or utility holidays
#
# Modes (priority order):
#   1. PEAK LOCKOUT: Plug OFF, no grid (unless SOC <= SOC_FLOOR emergency)
#   2. PRE-PEAK:     Sliding trigger — charge when math says "now or never" for next peak
#   3. SAFETY NET:   SOC <= SOC_FLOOR on weekends/no-peak — grid charges (fallback only)
#   4. FULL:         SOC >= CHARGE_TARGET — sharp shutoff (30-min peak grace exception)
#   5. HOLD:         Between floor/target — battery drains, waiting for pre-peak trigger
#
# Adaptive learning:
#   Records SOC + plug state every run. Computes rolling drain/charge rates.
#   Calculates point-of-no-return for pre-peak charging automatically.
#
# Usage: Run via cron every 10-15 min. Script decides plug state.
#        Manual override: $0 on|off (bypasses schedule)
#        Status check:    $0 status
#        Rate check:      $0 rates

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Load configuration from .env
if [ -f "$SCRIPT_DIR/.env" ]; then
    set -a
    source "$SCRIPT_DIR/.env"
    set +a
elif [ -f "$HOME/.tou-arbitrage.env" ]; then
    set -a
    source "$HOME/.tou-arbitrage.env"
    set +a
else
    echo "ERROR: No .env file found. Copy .env.example to .env and configure." >&2
    exit 1
fi

# Timezone for utility rate schedule
export TZ="${TZ:-America/Phoenix}"

# Resolve paths (default to relative paths if not set)
LOG_DIR="${LOG_DIR:-$SCRIPT_DIR/logs}"
DATA_DIR="${DATA_DIR:-$SCRIPT_DIR/data}"
HOLIDAY_FILE="${HOLIDAY_FILE:-$SCRIPT_DIR/holidays.txt}"

LOG="$LOG_DIR/tou-schedule.log"
SOC_FILE="$DATA_DIR/tou-soc-state.txt"
RATE_FILE="$DATA_DIR/tou-rate-learn.txt"
ENERGY_CSV="$DATA_DIR/energy-history.csv"

# Battery parameters (from .env or defaults)
CAPACITY_WH="${CAPACITY_WH:-1056}"
AVG_DRAW_W="${AVG_DRAW_W:-170}"
SOC_FLOOR="${SOC_FLOOR:-20}"
CHARGE_TARGET="${CHARGE_TARGET:-95}"
PREPEAK_BUFFER_HRS="${PREPEAK_BUFFER_HRS:-1}"
MAX_OBSERVATIONS="${MAX_OBSERVATIONS:-48}"
DEFAULT_DRAIN_PCT_HR="${DEFAULT_DRAIN_PCT_HR:-12}"
DEFAULT_CHARGE_PCT_HR="${DEFAULT_CHARGE_PCT_HR:-45}"

# Smart plug config (from .env)
PLUG_IP="${PLUG_IP:?Set PLUG_IP in .env}"
PLUG_AUTH="${PLUG_AUTH:?Set PLUG_AUTH in .env}"
PLUG_SWITCH="${PLUG_SWITCH:?Set PLUG_SWITCH in .env}"

# SOC script (optional — falls back to estimation if not configured)
GET_SOC_SCRIPT="${GET_SOC_SCRIPT:-$SCRIPT_DIR/get_soc.py}"
GET_SOC_PYTHON="${GET_SOC_PYTHON:-python3}"

# Push notifications (optional)
NTFY_URL="${NTFY_URL:-}"
NTFY_TOKEN="${NTFY_TOKEN:-}"

# Summer month range
SUMMER_START="${SUMMER_START_MONTH:-5}"
SUMMER_END="${SUMMER_END_MONTH:-10}"

mkdir -p "$LOG_DIR" "$DATA_DIR"

log_msg() { echo "$(date '+%Y-%m-%d %H:%M %Z') $1" >> "$LOG"; }

# --- Estimated SOC tracking ---
# Records when battery started draining (plug OFF) and estimates current SOC

save_drain_start() {
    local starting_soc="${1:-100}"
    echo "drain_start=$(date +%s)" > "$SOC_FILE"
    echo "start_soc=$starting_soc" >> "$SOC_FILE"
}

get_estimated_soc() {
    [ ! -f "$SOC_FILE" ] && echo "100" && return
    source "$SOC_FILE"
    [ -z "$drain_start" ] && echo "100" && return
    now=$(date +%s)
    elapsed_hrs=$(echo "scale=2; ($now - $drain_start) / 3600" | bc)
    used_wh=$(echo "scale=0; $elapsed_hrs * $AVG_DRAW_W" | bc)
    soc=$(echo "scale=0; $start_soc - ($used_wh * 100 / $CAPACITY_WH)" | bc)
    [ "$soc" -lt 0 ] 2>/dev/null && soc=0
    echo "$soc"
}

clear_drain_state() {
    rm -f "$SOC_FILE"
}

# --- Adaptive rate learning ---
# Records SOC observations, computes rolling charge/drain rates from real data

record_observation() {
    local soc="$1" state="$2"
    echo "$(date +%s) $soc $state" >> "$RATE_FILE"
    # Keep only recent observations
    if [ -f "$RATE_FILE" ]; then
        tail -n "$MAX_OBSERVATIONS" "$RATE_FILE" > "${RATE_FILE}.tmp"
        mv "${RATE_FILE}.tmp" "$RATE_FILE"
    fi
}

get_learned_rates() {
    # Returns two values: drain_pct_hr charge_pct_hr
    if [ ! -f "$RATE_FILE" ] || [ "$(wc -l < "$RATE_FILE")" -lt 3 ]; then
        echo "$DEFAULT_DRAIN_PCT_HR $DEFAULT_CHARGE_PCT_HR"
        return
    fi

    local drain_sum=0 drain_n=0 charge_sum=0 charge_n=0
    local prev_ts="" prev_soc="" prev_state=""

    while read ts soc state; do
        if [ -n "$prev_ts" ] && [ "$prev_state" = "$state" ]; then
            local delta_hrs=$(echo "scale=4; ($ts - $prev_ts) / 3600" | bc)
            # Skip if interval too short (< 12 min) or too long (> 3 hrs)
            if [ "$(echo "$delta_hrs >= 0.2" | bc)" -eq 1 ] && [ "$(echo "$delta_hrs <= 3" | bc)" -eq 1 ]; then
                if [ "$state" = "OFF" ] && [ "$soc" -lt "$prev_soc" ]; then
                    local rate=$(echo "scale=2; ($prev_soc - $soc) / $delta_hrs" | bc)
                    drain_sum=$(echo "$drain_sum + $rate" | bc)
                    drain_n=$((drain_n + 1))
                elif [ "$state" = "ON" ] && [ "$soc" -gt "$prev_soc" ]; then
                    local rate=$(echo "scale=2; ($soc - $prev_soc) / $delta_hrs" | bc)
                    charge_sum=$(echo "$charge_sum + $rate" | bc)
                    charge_n=$((charge_n + 1))
                fi
            fi
        fi
        prev_ts="$ts"; prev_soc="$soc"; prev_state="$state"
    done < "$RATE_FILE"

    local drain_rate=$DEFAULT_DRAIN_PCT_HR
    local charge_rate=$DEFAULT_CHARGE_PCT_HR
    [ "$drain_n" -gt 0 ] && drain_rate=$(echo "scale=1; $drain_sum / $drain_n" | bc)
    [ "$charge_n" -gt 0 ] && charge_rate=$(echo "scale=1; $charge_sum / $charge_n" | bc)

    echo "$drain_rate $charge_rate"
}

# --- Pre-peak intelligence ---

get_next_peak_epoch() {
    # Returns epoch of next peak start, or 0 if none upcoming
    local hour="$1" month="$2" dow="$3"

    # No peak on weekends
    [ "$dow" -ge 6 ] && echo "0" && return
    # No peak on holidays
    [ -f "$HOLIDAY_FILE" ] && grep -q "^$(date +%Y-%m-%d)$" "$HOLIDAY_FILE" && echo "0" && return

    local midnight=$(date -d "$(date +%Y-%m-%d)" +%s)

    if [ "$month" -ge "$SUMMER_START" ] && [ "$month" -le "$SUMMER_END" ]; then
        # Summer: peak starts at 14 (2pm)
        if [ "$hour" -lt 14 ]; then
            echo $((midnight + 14 * 3600))
        elif [ "$hour" -ge 20 ]; then
            local tom_dow=$(date -d "+1 day" +%u)
            [ "$tom_dow" -ge 6 ] && echo "0" && return
            echo $((midnight + 24 * 3600 + 14 * 3600))
        else
            echo "0"  # Currently in peak
        fi
    else
        # Winter: peaks at 5am and 5pm
        if [ "$hour" -lt 5 ]; then
            echo $((midnight + 5 * 3600))
        elif [ "$hour" -ge 9 ] && [ "$hour" -lt 17 ]; then
            echo $((midnight + 17 * 3600))
        elif [ "$hour" -ge 21 ]; then
            local tom_dow=$(date -d "+1 day" +%u)
            [ "$tom_dow" -ge 6 ] && echo "0" && return
            echo $((midnight + 24 * 3600 + 5 * 3600))
        else
            echo "0"  # Currently in peak
        fi
    fi
}

needs_prepeak_charge() {
    # Returns 1 if we must start charging now to hit 100% before peak, 0 otherwise
    local soc="$1" hour="$2" month="$3" dow="$4"

    local next_peak=$(get_next_peak_epoch "$hour" "$month" "$dow")
    [ "$next_peak" -eq 0 ] 2>/dev/null && echo "0" && return

    local now=$(date +%s)
    local hrs_until=$(echo "scale=2; ($next_peak - $now) / 3600" | bc)
    [ "$(echo "$hrs_until <= 0" | bc)" -eq 1 ] && echo "0" && return

    # Already at 100%? No charge needed
    [ "$soc" -ge 100 ] && echo "0" && return

    local rates=$(get_learned_rates)
    local charge_rate=$(echo "$rates" | awk '{print $2}')
    local pct_needed=$((100 - soc))
    local hrs_to_full=$(echo "scale=2; $pct_needed / $charge_rate" | bc)
    local hrs_needed=$(echo "scale=2; $hrs_to_full + $PREPEAK_BUFFER_HRS" | bc)

    if [ "$(echo "$hrs_needed >= $hrs_until" | bc)" -eq 1 ]; then
        echo "1"
    else
        echo "0"
    fi
}

get_real_soc() {
    if [ -f "$GET_SOC_SCRIPT" ]; then
        soc=$("$GET_SOC_PYTHON" "$GET_SOC_SCRIPT" 2>/dev/null)
        if [ $? -eq 0 ] && [ -n "$soc" ] && [ "$soc" -ge 0 ] 2>/dev/null && [ "$soc" -le 100 ] 2>/dev/null; then
            echo "$soc"
            return 0
        fi
    fi
    return 1
}

get_soc() {
    real=$(get_real_soc)
    if [ $? -eq 0 ]; then
        echo "$real"
        echo "real"
    else
        echo "$(get_estimated_soc)"
        echo "est"
    fi
}

ntfy_alert() {
    [ -z "$NTFY_URL" ] && return
    curl -s -m 10 \
        ${NTFY_TOKEN:+-H "Authorization: Bearer $NTFY_TOKEN"} \
        -H "Title: TOU Battery" -H "Priority: high" \
        -d "$1" "$NTFY_URL" > /dev/null 2>&1
}

turn_on() {
    curl -s -m 10 --digest -u "$PLUG_AUTH" -X POST "http://$PLUG_IP/$PLUG_SWITCH/turn_on" > /dev/null 2>&1
}

turn_off() {
    curl -s -m 10 --digest -u "$PLUG_AUTH" -X POST "http://$PLUG_IP/$PLUG_SWITCH/turn_off" > /dev/null 2>&1
}

get_state() {
    # Extract plug state — works with ESPHome REST API
    local switch_id=$(echo "$PLUG_SWITCH" | sed 's/%20/_/g' | tr '[:upper:]' '[:lower:]')
    curl -s -m 10 --digest -u "$PLUG_AUTH" "http://$PLUG_IP/$switch_id" 2>/dev/null | grep -o '"state":"[A-Z]*"' | cut -d'"' -f4
}

# Manual override
if [ "$1" = "on" ]; then turn_on; log_msg "MANUAL ON"; exit 0; fi
if [ "$1" = "off" ]; then turn_off; log_msg "MANUAL OFF"; exit 0; fi

MONTH=$(date +%-m)
HOUR=$(date +%-H)
DOW=$(date +%u)  # 1=Mon, 7=Sun
TODAY=$(date +%Y-%m-%d)

if [ "$1" = "status" ]; then
    state=$(get_state)
    soc_out=$(get_soc)
    soc_val=$(echo "$soc_out" | head -1)
    soc_src=$(echo "$soc_out" | tail -1)
    rates=$(get_learned_rates)
    drain_r=$(echo "$rates" | awk '{print $1}')
    charge_r=$(echo "$rates" | awk '{print $2}')
    next_peak=$(get_next_peak_epoch "$HOUR" "$MONTH" "$DOW")
    if [ "$next_peak" -gt 0 ] 2>/dev/null; then
        hrs_until=$(echo "scale=1; ($next_peak - $(date +%s)) / 3600" | bc)
        prepeak=$(needs_prepeak_charge "$soc_val" "$HOUR" "$MONTH" "$DOW")
        [ "$prepeak" -eq 1 ] && pk_flag=" ** CHARGE NOW **" || pk_flag=""
        peak_info="next peak in ${hrs_until}h${pk_flag}"
    else
        peak_info="no upcoming peak"
    fi
    echo "Plug: $state | SOC: ${soc_val}% (${soc_src}) | drain: ${drain_r}%/hr charge: ${charge_r}%/hr | $peak_info"
    exit 0
fi

if [ "$1" = "rates" ]; then
    rates=$(get_learned_rates)
    drain_r=$(echo "$rates" | awk '{print $1}')
    charge_r=$(echo "$rates" | awk '{print $2}')
    obs=$([ -f "$RATE_FILE" ] && wc -l < "$RATE_FILE" || echo "0")
    echo "Drain: ${drain_r}%/hr | Charge: ${charge_r}%/hr | Observations: $obs"
    [ -f "$RATE_FILE" ] && echo "--- Last 5 observations ---" && tail -5 "$RATE_FILE" | while read ts soc state; do
        echo "  $(date -d @$ts '+%Y-%m-%d %H:%M') SOC=${soc}% plug=$state"
    done
    exit 0
fi

# Determine season and peak hours
IS_PEAK=0

if [ "$MONTH" -ge "$SUMMER_START" ] && [ "$MONTH" -le "$SUMMER_END" ]; then
    SEASON="summer"
    # Peak: 2pm to 8pm
    if [ "$HOUR" -ge 14 ] && [ "$HOUR" -lt 20 ]; then
        IS_PEAK=1
    fi
else
    SEASON="winter"
    # Peak: 5am-9am AND 5pm-9pm
    if [ "$HOUR" -ge 5 ] && [ "$HOUR" -lt 9 ]; then
        IS_PEAK=1
    fi
    if [ "$HOUR" -ge 17 ] && [ "$HOUR" -lt 21 ]; then
        IS_PEAK=1
    fi
fi

# Weekends and holidays — no peak, but still battery-first
if [ "$DOW" -ge 6 ]; then
    IS_PEAK=0
    SEASON="${SEASON}/weekend"
fi
if [ -f "$HOLIDAY_FILE" ] && grep -q "^${TODAY}$" "$HOLIDAY_FILE"; then
    IS_PEAK=0
    SEASON="${SEASON}/holiday"
fi

current=$(get_state)
soc_out=$(get_soc)
soc_val=$(echo "$soc_out" | head -1)
soc_src=$(echo "$soc_out" | tail -1)

if [ "$IS_PEAK" -eq 1 ]; then
    # PEAK — battery only, no grid, period (unless emergency)
    if [ "$soc_val" -le "$SOC_FLOOR" ]; then
        if [ "$current" != "ON" ]; then
            turn_on
            clear_drain_state
            log_msg "EMERGENCY ON soc=${soc_val}% (${soc_src}) $SEASON peak hour=$HOUR"
            ntfy_alert "Emergency grid charge -- battery at ${soc_val}% (${soc_src}) during $SEASON peak (hour $HOUR)"
        fi
    else
        if [ "$current" != "OFF" ]; then
            turn_off
            save_drain_start "$soc_val"
            log_msg "OFF $SEASON peak hour=$HOUR soc=${soc_val}% (${soc_src})"
        fi
    fi
else
    # OFF-PEAK — battery-first with adaptive pre-peak intelligence
    prepeak=$(needs_prepeak_charge "$soc_val" "$HOUR" "$MONTH" "$DOW")

    if [ "$prepeak" -eq 1 ]; then
        # Point of no return — must charge now to reach 100% before peak
        if [ "$current" != "ON" ]; then
            turn_on
            clear_drain_state
            rates=$(get_learned_rates)
            charge_r=$(echo "$rates" | awk '{print $2}')
            next_peak=$(get_next_peak_epoch "$HOUR" "$MONTH" "$DOW")
            hrs_until=$(echo "scale=1; ($next_peak - $(date +%s)) / 3600" | bc)
            log_msg "PRE-PEAK CHARGE soc=${soc_val}% (${soc_src}) $SEASON hour=$HOUR -- peak in ${hrs_until}h, charge_rate=${charge_r}%/hr"
            ntfy_alert "Pre-peak charge started -- SOC ${soc_val}%, peak in ${hrs_until}h"
        fi
    elif [ "$soc_val" -le "$SOC_FLOOR" ]; then
        # Safety net — no upcoming peak (weekend/holiday) and battery critically low
        if [ "$current" != "ON" ]; then
            turn_on
            clear_drain_state
            log_msg "SAFETY CHARGE soc=${soc_val}% (${soc_src}) <= ${SOC_FLOOR}% $SEASON hour=$HOUR -- no peak ahead"
            ntfy_alert "Safety charge -- battery at ${soc_val}% with no upcoming peak"
        fi
    elif [ "$soc_val" -ge "$CHARGE_TARGET" ]; then
        # SOC at target — sharp shutoff unless near peak (30-min grace)
        if [ "$current" != "OFF" ]; then
            next_peak_epoch=$(get_next_peak_epoch "$HOUR" "$MONTH" "$DOW")
            near_peak=0
            if [ "$next_peak_epoch" -gt 0 ] 2>/dev/null; then
                mins_until=$(( (next_peak_epoch - $(date +%s)) / 60 ))
                [ "$mins_until" -le 30 ] && [ "$mins_until" -ge 0 ] && near_peak=1
            fi

            if [ "$near_peak" -eq 1 ]; then
                log_msg "PEAK HOLD soc=${soc_val}% (${soc_src}) $SEASON hour=$HOUR -- peak in ${mins_until}m, topped off"
            else
                turn_off
                save_drain_start "$soc_val"
                log_msg "CHARGE DONE soc=${soc_val}% (${soc_src}) >= ${CHARGE_TARGET}% $SEASON hour=$HOUR -- battery mode"
            fi
        fi
    else
        # Between floor and target — hold current state (hysteresis)
        log_msg "HOLD soc=${soc_val}% (${soc_src}) $SEASON hour=$HOUR plug=$current"
    fi
fi

# Record observation for rate learning (after decision, before exit)
new_state=$(get_state)
record_observation "$soc_val" "$new_state"

# Energy history CSV (charge/discharge tracking)
if [ ! -f "$ENERGY_CSV" ]; then
    echo "timestamp,soc,soc_source,plug,season,is_peak" > "$ENERGY_CSV"
fi
echo "$(date '+%Y-%m-%d %H:%M'),$soc_val,$soc_src,$new_state,$SEASON,$IS_PEAK" >> "$ENERGY_CSV"
