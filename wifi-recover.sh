#!/usr/bin/env bash
# wifi-recover — bring BCM43602 Wi-Fi (MacBookPro13,2) back from a firmware
# hang or dead PCIe state, without rebooting.
#
# Recovery ladder (stops as soon as the interface is up):
#   1. brcmfmac driver unbind/bind        (firmware hang, e.g. PSM watchdog)
#   2. PCI remove + rescan of the card    (chip wedged: "MMIO read failed")
#      - waits up to 25 s for NetworkManager to associate on the rescued
#        card, then one gentle rebind, before any power cycling
#   3. root-port D3cold cycle + rescan    (card not reappearing after rescan)
#
# 2026-11-09 20:47 lesson: level 2 used to wait a flat 5 s for association
# before escalating - NetworkManager needs 5-15+ s on a freshly probed
# device, so a chip that had come back HEALTHY got the level-3 root-port
# power cycle 5 s later, and that double power cycle wedged the firmware
# (assoc rejects status 16 + EAPOL timeouts; reboot was the only way out -
# 2026-11-23: that D3cold cycle had cleared the FEM bit, see the last lesson;
# nothing was wedged, the fix just did not exist yet).
# Every level now waits for real association, and a rebind is preferred
# over the root-port power cycle as long as the card is on the bus.
#
# 2026-11-15 lesson: a recovered chip came back stranded on 2.4 GHz. The
# AP keeps 5 GHz on DFS channels (before and after its firmware update -
# the update is only what rebooted the AP mid-sleep, triggering the PSM
# watchdog hang on resume). Stranding causes: the firmware reload creates
# a brand-new phy that never saw the last `iw reg set` (iw reg get showed
# country 99 / DFS-UNSET, making DFS channels poor autoconnect candidates),
# and this script declared victory at the first "Connected", blessing
# whatever band won NetworkManager's association race - 2.4 is found first
# via active scan, and wpa_supplicant never roams bands later on its own.
# Recovery now re-pushes the global regdom while the fresh phy appears,
# and checks the band before calling it OK: 5 GHz is preferred when
# visible, 2.4 GHz remains a valid fallback.
#
# 2026-11-23 lesson: the "stranded on 2.4 GHz" state had a hardware cause.
# The S3 power cut - and this script's level-3 root-port D3cold cycle - is a
# power-on reset of the BCM43602, which clears ChipCommon chipcontrol bit 4
# (FEM control-pin mode). Apple EFI sets it at boot; neither brcmfmac nor the
# firmware ever does, so after every such reset the firmware rejects all 5 GHz
# associations (status 16) until the bit is set again BEFORE a firmware
# download - a plain rebind keeps whatever the bit is. Every (re)bind here now
# goes through macbook-wifi-fem (README issue 12); without the helper installed
# the ladder behaves exactly as before.
#
# Usage: sudo wifi-recover [-y]
#   -y  non-interactive (default asks before escalating levels 2/3)
#
# The card is found by ID (14e4:43ba), not address — it may not be at
# 02:00.0 after a Thunderbolt rescan.
set -u

ASK=1
[[ ${1:-} == -y ]] && ASK=0
if [[ $EUID -ne 0 ]]; then
  echo "Run as root: sudo $0" >&2; exit 1
fi

log() { echo "[wifi-recover] $*"; }

FEM=/usr/local/sbin/macbook-wifi-fem
# FEM control-pin mode (chipcontrol bit 4, README issue 12) around every
# firmware download. Both are no-ops without the helper installed.
fem_fix() {    # $1 = pci dev, $2 = label - card must be unbound at this point
  [[ -x $FEM ]] && "$FEM" fix "$1" "$2" </dev/null
  return 0
}
fem_rebind() {  # $1 = pci dev, $2 = label - unbind -> bit 4 -> bind -> regdom; always leaves it bound
  [[ -x $FEM ]] || return 1
  log "cycling $1 through macbook-wifi-fem ($2)"
  "$FEM" rebind "$1" "$2" </dev/null
}

confirm() {  # $1 = level description
  [[ $ASK -eq 0 ]] && return 0
  read -r -p "[wifi-recover] escalate to $1? [y/N] " ans
  [[ $ans == [yY]* ]]
}

find_card() {
  local dev
  for dev in /sys/bus/pci/devices/*; do
    if [[ $(cat "$dev/vendor") == 0x14e4 && $(cat "$dev/device") == 0x43ba ]]; then
      basename "$dev"; return 0
    fi
  done
  return 1
}

iface_up() {
  local dev=$1 ifc
  ifc=$(ls /sys/bus/pci/devices/$dev/net 2>/dev/null | head -1)
  [[ -n $ifc ]] || return 1
  ip link show "$ifc" >/dev/null 2>&1 || return 1
  # an unassociated STA sits at operstate "down" - count association too,
  # so a healthy-but-still-connecting chip is not escalated needlessly
  iw dev "$ifc" link 2>/dev/null | grep -q '^Connected' && return 0
  [[ $(cat /sys/class/net/$ifc/operstate) != down ]]
}

link_freq_mhz() {  # $1 = interface; prints e.g. 2412, empty when unlinked
  iw dev "$1" link 2>/dev/null | awk '$1=="freq:"{print int($2)}'
}

# A firmware reload (rebind or rescan) creates a fresh phy that never saw
# the last global regdom request - it comes up in world mode (country 99,
# DFS-UNSET), which makes DFS 5 GHz channels poor autoconnect candidates.
# Capture the global country before any recovery touches the phy; default
# to US if the machine has none set.
COUNTRY=$(iw reg get 2>/dev/null | awk '/^country/{gsub(/:/,"",$2); print $2; exit}')
[[ -z $COUNTRY || $COUNTRY == 00 ]] && COUNTRY=US

# Best-effort nudge onto 5 GHz: a recovered chip wins NetworkManager's
# association race on 2.4 (active scan finds it first), and nothing roams
# bands afterwards while 2.4 looks healthy. 2.4 stays the fallback if 5 GHz
# is absent, weak, or refuses the association - never a failure state.
prefer_5ghz() {  # $1 = pci dev
  local dev=$1 ifc ssid freq sig5
  ifc=$(ls /sys/bus/pci/devices/$dev/net 2>/dev/null | head -1)
  [[ -n $ifc ]] || return 0
  freq=$(link_freq_mhz "$ifc")
  [[ $freq =~ ^[0-9]+$ ]] || return 0
  (( freq >= 5000 )) && return 0
  ssid=$(iw dev "$ifc" link 2>/dev/null | awk '$1=="SSID:"{sub(/^[ \t]*SSID:[ \t]*/,""); print}')
  [[ -n $ssid ]] || return 0
  command -v nmcli >/dev/null 2>&1 || return 0
  sig5=$(nmcli -t -f SSID,FREQ,SIGNAL device wifi list ifname "$ifc" 2>/dev/null \
    | awk -F: -v s="$ssid" '$1==s && $2+0>=5000 {if ($3+0>m) m=$3+0} END{print m+0}')
  if (( sig5 < 30 )); then
    log "on 2.4 GHz; no usable 5 GHz for '$ssid' (best 5 GHz signal ${sig5}%) - staying put"
    return 0
  fi
  log "associated on 2.4 GHz but '$ssid' also has 5 GHz (signal ${sig5}%) - switching"
  nmcli -w 20 device wifi connect "$ssid" band a >/dev/null 2>&1 || true
  for _ in $(seq 1 25); do
    sleep 1
    iface_up "$dev" || continue
    freq=$(link_freq_mhz "$ifc")
    if [[ $freq =~ ^[0-9]+$ ]] && (( freq >= 5000 )); then
      log "now on 5 GHz (${freq} MHz)"
    else
      log "5 GHz did not stick - settled on 2.4 GHz (fine)"
    fi
    return 0
  done
  log "WARNING: still reconnecting 25 s after the 5 GHz switch attempt - NetworkManager should re-grab 2.4; verify with 'iw dev $ifc link'"
  return 0
}

# Poll for real association (not just operstate), then check the band
# before declaring success. Keeps the regdom re-pushed while polling,
# because `iw reg set` issued before the fresh phy exists is lost on it.
wait_associated() {  # $1 = pci dev, $2 = seconds, $3 = context for the OK log
  local dev=$1
  for _ in $(seq 1 "$2"); do
    sleep 1
    iw reg set "$COUNTRY" 2>/dev/null || true
    if iface_up "$dev"; then
      log "OK: interface up on $dev $3"
      prefer_5ghz "$dev"
      exit 0
    fi
    [[ -e /sys/bus/pci/devices/$dev ]] || break
  done
  return 1
}

show_state() {
  local dev=${1:-}
  log "recent wifi kernel messages:"
  dmesg | grep -iE 'brcmf|14e4:43ba' | tail -5 | sed 's/^/    /'
  [[ -z $dev ]] && return
  log "card $dev: runtime $(cat /sys/bus/pci/devices/$dev/power/runtime_status 2>/dev/null)"
}

DEV=$(find_card)

# --- Level 1: driver rebind ---------------------------------------------
if [[ -n $DEV ]] && [[ -e /sys/bus/pci/devices/$DEV/driver ]]; then
  log "level 1: rebinding brcmfmac on $DEV"
  echo "$DEV" > /sys/bus/pci/drivers/brcmfmac/unbind 2>/dev/null
  sleep 1
  fem_fix "$DEV" "level 1"          # chipcontrol bit 4 while the driver is off
  echo "$DEV" > /sys/bus/pci/drivers/brcmfmac/bind 2>/dev/null
  # NetworkManager needs 5-15 s to re-associate after a rebind - poll
  # instead of one blind check at a flat 10 s
  if ! wait_associated "$DEV" 20 "after rebind"; then
    log "rebind did not restore the interface"
    show_state "$DEV"
    confirm "level 2 (PCI remove/rescan of $DEV)" || exit 1
  fi
fi

# --- Level 2: PCI remove/rescan ------------------------------------------
if [[ -n $DEV ]]; then
  log "level 2: removing and rescanning $DEV"
  echo 1 > /sys/bus/pci/devices/$DEV/remove
  sleep 1
else
  log "card not present in sysfs; trying plain rescan"
fi
echo 1 > /sys/bus/pci/rescan
sleep 3
DEV=$(find_card)
if [[ -n $DEV ]]; then
  log "level 2: $DEV back after rescan - waiting up to 25 s for association"
  fem_rebind "$DEV" "level 2"      # the rescan auto-bound with the FEM bit still clear
  wait_associated "$DEV" 25 "after rescan"
  if [[ -e /sys/bus/pci/devices/$DEV ]]; then
    # Card on the bus but not associating: possibly wedged firmware. A
    # driver rebind (fresh firmware download) is far gentler than the
    # level-3 root-port D3cold cycle - try it before any power cycling.
    log "level 2: $DEV present but not associating - one rebind before power cycling"
    echo "$DEV" > /sys/bus/pci/drivers/brcmfmac/unbind 2>/dev/null
    sleep 1
    fem_fix "$DEV" "level 2 rebind"
    echo "$DEV" > /sys/bus/pci/drivers/brcmfmac/bind 2>/dev/null
    wait_associated "$DEV" 25 "after rebind"
  fi
fi
show_state "$DEV"

# --- Level 3: root-port D3cold cycle --------------------------------------
# Parent root port of the wifi card (ARPT); falls back to 0000:00:1d.3.
PORT=$(basename "$(dirname "$(readlink -f "/sys/bus/pci/devices/$DEV" 2>/dev/null || true)")" 2>/dev/null || true)
if [[ -z $PORT || ! -e /sys/bus/pci/devices/$PORT ]]; then
  PORT=0000:00:1d.3
fi
confirm "level 3 (D3cold power cycle of root port $PORT)" || { log "aborted"; exit 1; }
log "level 3: power-cycling root port $PORT"
echo 0 > "/sys/bus/pci/devices/$PORT/d3cold_allowed" 2>/dev/null
echo 1 > "/sys/bus/pci/devices/$PORT/remove" 2>/dev/null
sleep 2
echo 1 > /sys/bus/pci/rescan
sleep 3
DEV=$(find_card)
if [[ -n $DEV ]]; then
  log "level 3: $DEV back after root-port power cycle - waiting up to 25 s for association"
  fem_rebind "$DEV" "level 3"      # D3cold = power-on reset: the FEM bit is certainly clear
  wait_associated "$DEV" 25 "after root-port power cycle"
  if [[ -e /sys/bus/pci/devices/$DEV ]]; then
    show_state "$DEV"
    log "FAILED: $DEV on the bus but never associated (FEM bit restored, firmware loaded twice) - firmware wedged. Reboot (a warm reboot has always been enough here: 2026-11-25 journal review)."
    exit 2
  fi
fi

show_state "$DEV"
log "FAILED: card did not come back. Reboot (full power-off if a warm reboot is not enough)."
exit 2
