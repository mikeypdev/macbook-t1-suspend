# MacBookPro13,2 (T1) Linux suspend/resume — working setup (Arch)

Working after resume: **touchbar (display + buttons), wifi, ethernet, keyboard,
trackpad, TBT/USB-C, NVMe.** Sleep mode: real **S3 (deep)**, RTC-measured
standby. Based on the proven recipe from
[rcarmo/fedora-silverblue-macbook](https://github.com/rcarmo/fedora-silverblue-macbook)
(same machine, same kernel generation), ported to Arch.

## Root causes fixed (in causal order)

One line each; the full log with evidence, dead ends and dates is in
[`docs/root-causes.md`](docs/root-causes.md). The scripts cite these item
numbers as "README issue N" — keep the numbering stable.

1. **s2idle leaves the T1 touch-report MCU dead** — real S3 fixes it.
2. **Wifi firmware hangs across S3** — the card is PCI-removed before sleep and rescanned after.
3. **TBT/USB-C dies across S3** — upstream ports removed before sleep, rescan after resume.
4. **Instant wakes ~4s into S3** — ARPT and SPIT wake sources masked at suspend, restored at resume.
5. **Apple S3X NVMe must never enter D3cold** — pinned by a udev rule; the hook aborts the suspend otherwise.
6. **T1 needs the host sleep/wake message** — SOCW(0)/SOCW(1) from the `macbook_t1_socw` module.
7. **Driver regression during the s2idle era** — apple-touchbar reset-resume now invalidates its cached mode.
8. **Intermittent S3 instant-wake chain** — the hook re-suspends (bounded) after a <20 s wake with the lid closed.
9. **Wi-Fi dead after resume despite clean re-enumeration** — NetworkManager powersave pinned off, plus a post-resume watchdog.
10. **Wi-Fi watchdog raced the resume** — stale timers cancelled at suspend; recovery gets time before it is judged.
11. **5 GHz never survives deep S3** — the CLM theory, superseded by 12.
12. **5 GHz after resume — real cause: the S3 power cut clears the chip's FEM control-pin mode** — `macbook-wifi-fem` restores it until the upstream kernel patch ships.

## Install

Requires: Arch Linux, GRUB, DKMS, the T1 driver tree (the `apple-ib-drv`
sources plus the `macbook_t1_socw` module, which stock apple-ib-drv lacks;
take the packaged tree from
[rcarmo/fedora-silverblue-macbook `packaging/sources/macbook-t1-touchbar-*`](https://github.com/rcarmo/fedora-silverblue-macbook/tree/main/packaging/sources)
— AJ-dev-i60/t1-touchbar at 20d65c7 plus its fixes, see [Credits](#credits);
path overridable via `MBP_T1_DRVDIR=...`, default `/usr/src/apple-ib-drv-0.1`),
and the [`snd_hda_macbookpro`](https://github.com/davidjo/snd_hda_macbookpro)
DKMS package (`/usr/src/snd_hda_macbookpro-0.1`) for the audio fix.
`macbook-wifi-fem` needs `python3` and `pciutils` (`setpci`), both in the base
install. Secure Boot must be off (or set up DKMS module signing).

    sudo ./apply-suspend-fix.sh

Reboot, then run the automated test:

    sudo ./test/mbp132-auto-test.sh 1 180

Machine sleeps ~3 min, wakes itself by RTC (screen stays black — one keypress
lights it), then check `logs/latest` + tap the bar. Held duration must equal
the requested seconds; EARLY WAKE lines indicate a new wake source.

## Files

| File | Installs to | Role |
|---|---|---|
| `apply-suspend-fix.sh` | — | installer: GRUB `mem_sleep_default=deep` (no pcie_port_pm), sleep.conf, hooks, udev rules, DKMS rebuild |
| `hooks/macbook-sleep-hook` | /usr/local/sbin | pre: force deep, NVMe guard, wifi PCI remove (rebind alone wedges the chip), CS8409 codec idle (profile off + autosuspend 0), TBT removal, XHC1/ARPT/SPIT/LID0(if lid open) wake masks, SOCW(0). post: SOCW(1), TBT rescan, wifi rescan + `macbook-wifi-fem rebind` (FEM bit, issue 12) + power_save off, wake restores, codec profile restore, touchbar mode re-send (idle_timeout -2 → saved); pre and post log power source + ARPT-port runtime-PM state (`pre/post: power:` lines, 2026-11-25) |
| `hooks/macbook-thunderbolt-remove-rescan` | /usr/local/sbin | TBT upstream-port removal before sleep + rescan/retries after (journal tag: thunderbolt-remove-rescan) |
| `hooks/macbook-wifi-watchdog` | /usr/local/sbin | +45 s after every resume: enforce 802.11 power_save off (NM re-enables it on the re-probed device), rebind through macbook-wifi-fem (FEM bit, issue 12) if nothing associated, then wifi-recover ladder; waits out the post-hook recovery before judging; 5 GHz check is LOG-ONLY ("5g-check:" lines: post-resume band, 5G BSS visibility when stranded) — active roaming removed after `wpa_cli roam` dropped the link on warm firmware (journal tag: macbook-sleep "watchdog:") |
| `systemd/90-mbp132-deep.conf` | /etc/systemd/sleep.conf.d | SuspendState=mem, MemorySleepMode=deep |
| `systemd/50-mbp132-s3.conf` | systemd-suspend.service.d | ExecStartPre/ExecStopPost = the hook |
| `systemd/61-mbp132-nvme-d3cold.rules` | /etc/udev/rules.d | NVMe d3cold_allowed=0 |
| `systemd/99-mbp132-usbc-runtime.rules` + `systemd/macbook-usbc-runtime.service` | udev/systemd | keep Alpine Ridge USB3 root hubs runtime-awake (USB-C hotplug detection) |
| `hooks/macbook-pcie-aspm-l1` + `systemd/macbook-pcie-aspm-l1.service` | /usr/local/sbin + systemd | enable PCIe ASPM L1 (LnkCtl bit 1) on validated links at boot, re-applied after every resume by the sleep hook: Apple firmware ships ASPM disabled and never grants Linux _OSC control (policy write = EPERM) even though both link ends advertise L1 (macOS enables it). Measured −2.2 W awake on battery (journal tag: macbook-aspm) |
| `wifi-recover.sh` | /usr/local/sbin/wifi-recover | Wi-Fi recovery ladder: brcmfmac rebind → PCI remove/rescan → ARPT root-port D3cold cycle, with up to 25 s association wait per level and every (re)bind through `macbook-wifi-fem` (issue 12) (NM needs 5-15+ s on a freshly probed device; the wait re-pushes `iw reg set US` every poll — warm-reloaded firmware comes up with no country, see issue 11) and a rebind preferred over power cycling while the card is on the bus; if recovered onto 2.4 GHz with a 5G BSS ≥30 signal it retries `nmcli ... band a` once (fails gracefully on warm firmware); manual `sudo wifi-recover [-y]`, also driven automatically by the watchdog |
| `hooks/macbook-wifi-fem` | /usr/local/sbin | restores BCM43602 ChipCommon `chipcontrol` bit 4 (FEM control-pin mode, set only by EFI, cleared by every power-on reset) before a firmware download: `rebind` = wait for the netdev → unbind → setpci BAR0 window 0x18000000 → python3 MMIO `0x28 |= 0x10` via `resource0` → bind → `iw reg set`; also `fix` (card unbound) and `status`. Guards: this model + `14e4:43ba` + `106b:0157`, never while bound, only bit 4, MMIO sanity check, power pinned D0. Called from the post hook, the watchdog and every wifi-recover (re)bind (journal tag: macbook-sleep "fem:") |
| `test/mbp132-auto-test.sh` | — | unattended S3 test: RTC self-wake, wake-source capture, GPE deltas, T1/TBT/wifi verdicts → `logs/latest` |
| apple-ib-drv (external, `MBP_T1_DRVDIR`) | DKMS apple-ib-drv/0.1 | apple-ibridge + apple-touchbar + macbook_t1_socw |
| `cs8409-resume-fix/` | /usr/src/snd_hda_macbookpro-0.1 (patch_cirrus/) | CS8409 audio resume fix: re-runs Apple boot setup after S3 (port of Fedora patch 0002; param `resume_reinit`) |
| `systemd/tlp-20-usb.conf` | /etc/tlp.d/20-usb.conf | TLP: USB autosuspend denylist by USB id (1d6b:0003 root hubs) so Alpine Ridge USB-C hotplug stays working (PCI id in stock config matched nothing) |
| `systemd/tlp-40-battery.conf` | /etc/tlp.d/40-battery.conf | TLP: battery-mode CPU tuning — EPP `power`, turbo off, PCIe runtime PM (idle draw was ~3x macOS) |
| `systemd/50-mbp132-touchbar-idle.conf` | /etc/modprobe.d/50-mbp132-touchbar-idle.conf | apple_touchbar `idle_timeout=30`: strip display sleeps 30 s after last activity (T1 USB itself can never runtime-suspend — gnome-shell holds the input node open) |
| `apple-ib-t1-idle-off.patch` | /usr/src/apple-ib-drv-0.1 (apple-touchbar.c) | T1 driver fix: idle timeout now blanks the strip via MODE_SET (display ops are a no-op on T1, so the stock idle logic never actually turned it off); input restores the fn mode |
| `systemd/tlp-30-wifi.conf` | /etc/tlp.d/30-wifi.conf | TLP: disable 802.11 power save (BCM43602 PSM watchdog firmware hang); boot-time only — the NM conf below covers the resume re-probe |
| `systemd/networkmanager-wifi-powersave.conf` | /etc/NetworkManager/conf.d/macbook-wifi-powersave.conf | NetworkManager: wifi.powersave=1 — NM re-applies its setting at every wifi device init (i.e. every resume re-probe), after TLP already ran; without this, power save comes back on at each resume |
| `firmware/brcmfmac43602-pcie.txt` | /lib/firmware/brcm/ | Broadcom BCM43602 NVRAM (macaddr zeroed — the driver uses the real MAC anyway); `ccode=US` regrev=245 — no effect alone, kept to pair with the CLM blob (issue 11; CLM path shelved by 12) |

## Power / battery

Busy-session draw on battery went 12.8 W → 10.5 W → **8.3 W** (TLP battery
profile, then PCIe ASPM L1 via `macbook-pcie-aspm-l1`); macOS idles this
machine below 5 W. The audit, per-device costs and the remaining floor are in
[`docs/power-battery.md`](docs/power-battery.md).

## Known limitations

- **Keyboard cannot wake from suspend** (SPIT masked — ghost events woke it in
  ~4s). Wake with power button (short-press when awake = GNOME suspend menu
  action) or lid. Lid-open suspends also disable LID0 wake (GPE 0x6F fires
  immediately otherwise).
- Audio: CS8409 DKMS driver (`snd_hda_macbookpro`) with the resume fix —
  speakers work, also after S3. Installed by `cs8409-resume-fix/`
  (module param `resume_reinit`, default on). NEVER unbind/rebind 00:1f.3 or
  reload `snd_hda_codec_cs8409` in a boot that has already slept: S3 resets the
  codec subsystem ID and built-in audio is lost until reboot. Also never play
  to `hw:0,0`/`plughw:0,0` — no hardware volume control (VERY loud).
- gsettings `caps:escape` (interim ESC workaround) can be reset now:
  `gsettings reset org.gnome.desktop.input-sources xkb-options`.
- 5 GHz after resume depends on `macbook-wifi-fem` until the kernel
  carries the upstream BCM43602 FEM patch (item 12). Check with
  `journalctl -t macbook-sleep -b | grep 'fem:'` — one line per resume:
  `(set)` = the bit was restored, `(already set)` = power survived.
  Without the helper installed the ladder silently falls back to the old
  behaviour (2.4 GHz). Never widen its PCI subsystem match, never run it
  against a bound card, never touch bits other than 4.
- PCIe ASPM L1 is applied by setpci (`macbook-pcie-aspm-l1`) because firmware
  never grants Linux _OSC ASPM control. If a firmware/kernel update ever
  starts granting it (`policy` write stops returning EPERM), prefer native
  `pcie_aspm.policy=powersave` and drop the unit.

## Credits

A two-way collaboration with
[rcarmo/fedora-silverblue-macbook](https://github.com/rcarmo/fedora-silverblue-macbook)
(Fedora Silverblue, same machine). This kit started from that repo's S3 recipe
and driver packaging, and patches from here have gone back into it: its Touch
Bar package 0.1.20261110 ports this repo's `apple-ib-t1-idle-off.patch`.

- [AJ-dev-i60/t1-touchbar](https://github.com/AJ-dev-i60/t1-touchbar) at 20d65c7
  (GPL-2.0; `apple-ib-drv`, originally by Ronald Tschalär and maintained at
  [t2linux/apple-ib-drv](https://github.com/t2linux/apple-ib-drv)) — the T1
  driver: apple-ibridge and apple-touchbar. `apple-ib-t1-idle-off.patch` patches it.
- [rcarmo/fedora-silverblue-macbook](https://github.com/rcarmo/fedora-silverblue-macbook)
  (MIT for hooks and scripts, GPL-2.0 for driver sources and patches):
  `hooks/macbook-thunderbolt-remove-rescan` (verbatim from
  `rebuild-kit/files/usr/local/sbin/`, 2026-11-02 revision),
  `hooks/macbook-sleep-hook` (ported from the same directory, since diverged),
  `cs8409-resume-fix/` (port of
  `packaging/patches/0002-cs8409-apple-probe-op-and-resume-reinit.patch`), and
  the T1 driver tree the installer builds (`packaging/sources/macbook-t1-touchbar-*`:
  AJ-dev-i60/t1-touchbar plus its reset-resume cache fix, patch 0001, and the
  `macbook_t1_socw` module adapted from simbilim/omarchy-macbookpro13-3-t1).
  The "Fedora SLEEP.md" / "KNOWN-ISSUES" citations in `docs/root-causes.md`
  are its `docs/SLEEP.md` and `docs/KNOWN-ISSUES.md`.
- [davidjo/snd_hda_macbookpro](https://github.com/davidjo/snd_hda_macbookpro)
  (GPL-2.0) — `cs8409-resume-fix/cirrus_apple.h` is a modified copy of its
  `patch_cirrus/cirrus_apple.h`.
- ["wifi: brcmfmac: pcie: restore FEM control pin mode on Apple BCM43602"](https://lore.kernel.org/all/20261101172011.1591620-1-dolph-in@yandex.ru/)
  (Sergey Armodin, wireless-next v3) — the upstream kernel fix that
  `hooks/macbook-wifi-fem` stands in for.

## License

See [LICENSE](LICENSE): MIT for this repo's scripts, hooks and config;
GPL-2.0 for `cs8409-resume-fix/` and `apple-ib-t1-idle-off.patch`; the NVRAM
file is board data read from this machine and is not licensed here.
