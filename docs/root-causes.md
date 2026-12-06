# Root causes fixed (in causal order)

Investigation log for this setup. Item numbers are cited by the scripts as
"README issue N"; keep the numbering stable.

1. **s2idle leaves the T1 touch-report MCU dead** — display/commands work, input
   never returns (no USB-level or ACPI-level revival exists). Real S3 fixes it.
2. **Wifi firmware hangs across S3** — brcmfmac is unbound before sleep, rebound
   after (NVRAM/firmware files untouched; it re-probes the standard paths).
3. **TBT/USB-C dies across S3** (firmware cuts controller power; bridges come
   back with collapsed windows) — upstream ports removed cleanly before sleep,
   rescan after resume. Tree returns on the first rescan after any sleep ≥ ~60s.
4. **Instant wakes ~4s into S3** — two wake sources on this unit: ARPT (wifi
   PCIe PME; unbinding does NOT mask it) and SPIT (keyboard SPI; ghost events).
   Both masked at suspend, restored at resume.
5. **Apple S3X NVMe (106b:2003) must never enter D3cold** — machine would not
   wake. udev rule pins `d3cold_allowed=0` at boot; the hook re-checks and
   ABORTS the suspend if it cannot be set.
6. **T1 needs the host sleep/wake message** — ASOC.SOCW(0) before sleep, SOCW(1)
   first thing after wake (without SOCW(1) the bar stays dark). Sent by the
   `macbook_t1_socw` DKMS module (never evaluates anything at load;
   `apple_ibridge skip_acpi_power=1` stays REQUIRED — SOCW(1) at probe
   hard-freezes T1 Macs).
7. **Driver regression during the s2idle era** — apple-touchbar's `reset_work`
   (extra `usb_reset_device` after resume) wedged the touch MCU after S3.
   Driver is now the Fedora-proven minimal version: `.resume`/`.reset_resume` =
   reset-resume that INVALIDATES the cached mode (stale cache = dark bar).
   Backup of the s2idle-era file: `apple-touchbar.c.bak-s2idle-hacks`, kept
   in the T1 driver source tree (`$MBP_T1_DRVDIR`), not in this repo.
8. **Intermittent S3 instant-wake chain (platform quirk, also on the reference
   machine, first trigger never attributed)** — occasionally something wakes
   S3 ~3-4 s after entry (gpe6D group = PWRB/XHC1/HDEF fires; no OS-visible
   wake source, lid state irrelevant). Any sleep <60 s leaves the TBT tree
   dead, and while it is dead further sleeps keep instant-waking; the chain
   clears once one sleep holds ≥60 s (reference: Fedora SLEEP.md 14:05-14:10,
   KNOWN-ISSUES "self-heals via logind re-suspend"). Their machine re-suspends
   while the lid stays closed; this one (on AC) stayed awake with a dead TB
   tree, which also looked like "wifi eventually died". Fix: the hook
   re-suspends automatically (bounded 5x) when it wakes <20 s with the lid
   closed. The hook also idles the CS8409 codec before the suspend sequence
   (profile off + autosuspend 0) as hardening, since an active-codec power-down
   inside the suspend path coincided with early wakes on 2026-11-03.
9. **Wi-Fi dead after resume despite clean re-enumeration (2026-11-05 12:45)** —
   two stacked causes. (a) NetworkManager re-applies its `wifi.powersave`
   setting every time it initializes a wifi device — i.e. every resume, when
   the hook's PCI rescan re-creates the card as a new phy, one second AFTER
   the hook turned power save off; TLP cannot counter (its resume hook runs
   while the card is still removed, and `tlp-pd` only serves GNOME's profile
   slider). A stale pre-kit NM conf had `wifi.powersave=2` (enable), so every
   resume rolled the dice on the documented PSM firmware hang. (b) Even with
   fresh firmware the chip sometimes comes up wedged: assoc rejects
   (status 16) + EAPOL timeouts; only a reboot recovered it (→ 12: not
   wedged — the FEM bit was clear after a power-on reset; the reboot let
   EFI set it again). Fix: NM conf
   pins `wifi.powersave=1` (disable) + a watchdog 45 s after every resume
   (`macbook-wifi-watchdog`) that enforces power_save off, rebinds brcmfmac
   if nothing associated, then escalates through `wifi-recover` (PCI
   remove/rescan → ARPT root-port D3cold cycle).
10. **Wi-Fi watchdog raced the resume and wedged a healthy chip (2026-11-09
    20:47)** - three stacked bugs, all fixable without a reboot next time.
    Sequence: lid closed 20:34, the instant-wake chain re-suspended the box
    (issue 8) at 20:39:06 with the card PCI-removed; AC plugged in mid-sleep
    (did NOT wake it - lid open at 20:47:22 did, gpe6F). (a) A watchdog
    timer still pending from the resume before that re-suspend fired 0 s
    into the thaw (`--on-active` deadlines stay pending across the sleep)
    and saw "no wifi interface" while the card was deliberately removed.
    (b) Its `wifi-recover` level-2 rescan brought the card back healthy,
    but the flat 5 s association wait was shorter than NetworkManager's
    5-15+ s bring-up, so it escalated to the level-3 ARPT root-port D3cold
    cycle on a chip rescued 5 s earlier - and that double power cycle
    wedged the firmware (assoc rejects status 16 + EAPOL timeouts, same
    signature as 9b; reboot was the only way out — → 12: the D3cold cycle
    had cleared the FEM bit, nothing was wedged). (c) The post hook's
    attempt to schedule a watchdog for THIS resume failed ("unit already
    loaded" - transient units linger until GC), so nothing self-healed.
    Fixes: pre hook cancels pending watchdog timer+service at every suspend
    entry; post hook unloads leftovers before rescheduling (idempotent);
    the watchdog waits out the post-hook recovery before judging;
    `wifi-recover` waits up to 25 s for association after every level and
    prefers a driver rebind over the root-port power cycle while the card
    is on the bus.
11. **5 GHz never survives deep S3 — every resume lands on 2.4 GHz
    (2026-11-19)** — the warm-reloaded firmware cannot join DFS channels.
    Every S3 PCI-removes/rescans the card, so every resume re-probes *warm*:
    regdom `country 99`, no CLM/txcap blob (`brcmf_c_process_clm_blob: no
    clm_blob available` at every probe — linux-firmware ships none for
    43602). That firmware (a) rejects the 5 GHz associations
    (`CTRL-EVENT-ASSOC-REJECT ... status_code=16` — same signature as 9b's
    wedged chip, but the chip is healthy) and (b) misses the DFS BSSes in
    ~2 of 3 scans. The supplicant falls back to 2.4 GHz; the Country IE
    sets US only after that association and wpa_supplicant never roams
    bands. Cold boot joins ch 144 directly — only warm reloads break.
    Deeper sleeps → longer reject storms (2-day S3 → ~2 min of status-16s);
    a driver rebind reproduces the whole signature without suspending. This
    AP is a mesh with both 5G BSSes on DFS channels (ch 144 @ 5720,
    ch 52 @ 5260); no AP changes allowed. Tested and rejected: NVRAM
    `ccode=US` (regrev 245) — no effect alone, phy stays `country 99`
    (kept: pairs with CLM); `nmcli ... band a` re-connect — fails
    gracefully, settles on 2.4; `wpa_cli roam <5G-BSSID>` — **drops the
    link entirely on warm firmware** (2026-11-19 20:01 outage — never
    automate roaming). The watchdog's 5G handling is therefore log-only
    ("5g-check:" journal lines: on-5G / stranded-with-5G-visible /
    stranded-no-5G-scannable). Fix path (pending): extract CLM/txcap blobs
    from the on-disk macOS 12 (`C-43602*` `.clm_blob`/`.txcap_blob` under
    IO80211Family-adjacent bundles) →
    `firmware/brcmfmac43602-pcie.clm_blob`/`.txcap_blob` →
    `/lib/firmware/brcm/` → one `wifi-recover -y` rebind; verify the clm
    warning is gone, `iw reg get` shows US, and the first post-resume
    CONNECTED is 5 GHz. If DFS joins still fail after that, the next
    differential is Apple's newer firmware binary from macOS.
    **Superseded by 12 (2026-11-23):** the CLM theory was wrong — cold
    boot joins ch 144 with the very same `no clm_blob available` warning.
    What a warm reload really lacked was a register bit, not firmware data.
12. **5 GHz after resume — real cause: the S3 power cut clears the chip's
    FEM control-pin mode (2026-11-23)** — supersedes the theory in 11 and
    the "wedged" readings in 9b/10b. Apple EFI programs ChipCommon
    `chipcontrol` bit 4 (`CCTRL4360_DISCRETE_FEMCTRL_MODE`, brcmfmac
    `include/chipcommon.h`) at boot and nothing else does. Every power-on
    reset of the BCM43602 — the S3 power cut, `wifi-recover` level 3's
    root-port D3cold cycle — clears it; neither brcmfmac nor firmware
    7.35.177.61 re-sets it. From the next firmware download on, 5 GHz
    associations are rejected (`CTRL-EVENT-ASSOC-REJECT status_code=16`,
    all-zero BSSID — the exact signature 9b/10b/11 called "wedged") and NM
    settles on 2.4 GHz. A driver rebind preserves the bit (brcmfmac's
    watchdog reset on probe/remove is not a power-on reset), which is why
    rebinds "reproduced the signature" and only a reboot (EFI again) cured
    it; cold boot works because EFI set it. Upstream fix: "wifi: brcmfmac:
    pcie: restore FEM control pin mode on Apple BCM43602" (Sergey Armodin,
    wireless-next 2026-11, v3 — sets the bit before the firmware download;
    covers subsystem 0x0157). Interim until it ships: `hooks/macbook-wifi-fem`
    — with the driver unbound, points the BAR0 window (config 0x80) at
    ChipCommon (0x18000000), read-modify-writes `chipcontrol` (offset
    0x28) `|= 0x10` via `resource0`, binds again, re-pushes the regdom.
    Wired into the post hook (every resume, unconditional — sleep length
    does not predict the power cut; power source does - 57/57 battery
    resumes lost it before the helper), the watchdog's rebind and every
    `wifi-recover` (re)bind. Logged as `fem: <addr> chipcontrol
    0x01000000 -> 0x01000010 (set) [post-resume]`; the before-value is
    the per-resume verdict (0x014000xx = EFI's value survived,
    0x00000000/0x0100xxxx = power was cut). Guards: this model +
    `14e4:43ba` + `106b:0157` only (0x0157 collides with a 14,3 after
    reset; 0x0152 works with the bit clear), never while the driver is
    bound (it re-programs the window on every buscore access), only bit 4,
    MMIO sanity-checked (chipid low half 0xaa52 = BCM43602, AXI type, not
    0xffffffff), `power/control` pinned `on` (a driverless card under TLP
    `RUNTIME_PM_ON_BAT=auto` idles into D3hot). The macOS 12 kext survey
    (`AirPortBrcmNIC`: fw 7.77.111 + embedded CLM, nothing for 43602
    elsewhere) is kept as reference only — firmware content is not the
    defect. Cost: +2-3 s per resume for the
    extra bind cycle; drop the `rebind` calls once the kernel carries the
    patch (the helper then logs "already set").
    **Verified (2026-11-25, three resumes with the helper):** AC resume -
    `fem: ... chipcontrol cc=0x01400090 (already set)` -> 5 GHz: EFI's value
    survived S3 (bits 22, 20, 7, 4). Battery resume - `cc=0x00000000 ->
    0x00000010 (set)` -> 5 GHz, zero reject-16s, twice: the first 5 GHz
    battery resumes after 57 consecutive failures without the helper. On
    battery the chip is power-on-reset across S3 (every EFI bit gone, not
    just bit 4; bit 4 alone suffices for 5 GHz).
    **Journal correlation (120 resumes in 33 boots, classified by first
    association + reject-16 count):** power source is the strongest
    correlate. Boots that started on battery (ACPI `ADP1 off-line`): 11
    boots, 57 resumes, **0** on 5 GHz - the first resume of every boot
    included; nothing else that varied within them mattered (lid state,
    wake source, sleep length 4 s-40 h, kernel 7.2.14 vs 7.2.15, cold vs
    warm boot). Boots that started on AC: 22 boots, 63 resumes, 17 on 5 GHz
    in 11 boots. The journal cannot say more than that: the kernel logs
    `ADP1` only at boot and udev-triggered `tlp auto` runs are silent, so
    the power source of any individual past resume is unknown - "AC
    sometimes fails" is NOT established. No boot ever went fail -> 5 GHz
    (fits the bit model: cleared stays cleared until EFI runs again; also
    fits the machine simply staying unplugged). A warm reboot is enough to
    make 5 GHz possible again (fail -> 5 GHz successions across 12-14 s
    reboot gaps: 11-02 20:32 -> 20:41, 11-03 18:50 -> 19:07).
    **What power-cuts the chip on battery - open (2026-11-25):** two
    candidates. (A) Platform S3 policy: the firmware powers the Wi-Fi slot
    down on battery. (B) TLP: `RUNTIME_PM_ON_BAT=auto` (40-battery.conf)
    puts the ARPT root port `0000:00:1d.3` under runtime PM on battery
    (TLP 1.10's driver denylist has no `pcieport`); the pre hook's PCI
    remove leaves that port empty and it runtime-suspends 100 ms later
    (`runtime_suspended_time` +2.9 s across one battery cycle, 0 on AC),
    and with `d3cold_allowed=1` on port and card that may be D3cold =
    slot power off. A manual `power/control=on` pin did not settle it: in
    that cycle TLP re-applied at resume (a silent power_supply-change run
    ~1.5 s in, inferred from the port flipping back to `auto` and 208 ms
    of suspended time), 200 ms before the rescan, and the chip was reset
    again. Clean test = TLP's own denylist
    (`RUNTIME_PM_DENYLIST="0000:00:1d.3 0000:02:00.0"` in 30-wifi.conf,
    `tlp start`, one battery resume): `(already set)` = B -> fix in TLP,
    the per-resume rebind becomes a safety net; `(set)` with the port's
    `runtime_suspended_time` unchanged = A -> the helper stays
    load-bearing. Either way the helper handles the reset; this only
    decides whether it can be avoided. AP note: this AP's 5G network is on
    ch 64 @ 5320 (11-22 and 11-25), no longer the ch 144 @ 5720 quoted in
    11.
