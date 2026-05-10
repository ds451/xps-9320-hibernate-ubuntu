# Hibernation on the Dell XPS 13 Plus 9320 (Ubuntu 24.04)

Working hibernate-to-swapfile setup for the Dell XPS 13 Plus 9320 on Ubuntu
24.04 (kernel `6.17.0-1017-oem`). Includes a reproducible recipe, the
gotchas I hit along the way, and an important caveat about what
hibernation breaks on this hardware.

> **Status:** snapshot from May 2026, not actively maintained. Used in
> production by the author since February 2026; survives multiple
> hibernate cycles per day.

## TL;DR

- Suspend on this laptop is `s2idle` only (no S3) and **leaks 1–5%/h**.
  Useful for short pauses; not for overnight.
- Hibernate works fine — to a 20 GB swapfile, ~18 s resume time.
- The most reliable trigger is **lid-close → hibernate** on battery,
  **lid-close → suspend-then-hibernate** on AC. Don't rely on GNOME's
  idle-hibernate alone (it failed once during testing — see incident notes
  below).
- **⚠️ Hibernate breaks the internal IPU6 camera until reboot. Read the
  next section before applying.**

## ⚠️ Camera caveat — read this before setting up

On the Dell XPS 13 Plus 9320 (Alder Lake P, IPU6 + ov01a10 sensor), every
hibernate/resume cycle puts the internal camera into a state that
**userspace cannot recover from**. After resume:

```
ivsc_csi ...: mei-csi probed without device fwnode!
ov01a10 i2c-OVTI01A0:00: error -EIO: failed to find sensor
```

This is `Mode A` of the broader IPU6 bug pattern. Suspend (s2idle) does
*not* trigger it; only hibernate does. Module reload, PCI rescan, and
pre-hibernate driver-unload hooks have all been tested — none of them
recover the camera. **Only a full reboot does.**

The bug is upstream and tracked at:
**[Launchpad #2150370](https://bugs.launchpad.net/ubuntu/+source/linux-oem-6.17/+bug/2150370)** —
"IPU6 Camera Unrecoverable After Hibernation on Dell XPS 13 Plus 9320".

If you regularly need the camera, your options are:

1. **Don't enable hibernate**, accept the s2idle leak overnight.
2. **Enable hibernate but reboot before any video call** — the workflow
   used by the author (camera is for occasional calls, not daily work).
3. **Wait** for the upstream fix (subscribe to the LP bug above).

## What this setup gives you

- Hibernate-to-swapfile (20 GB) at any time — manual or via lid close.
- On battery: lid-close goes straight to hibernate.
- On AC: lid-close suspends first, then hibernates after 30 min.
- Idle does *nothing* — no surprise hibernation while watching a video.
- Resume in ~18 seconds (NVMe).

## Hardware / OS

- Dell XPS 13 Plus 9320 (Alder Lake P)
- Ubuntu 24.04 LTS
- Kernel: `linux-image-oem-24.04` (`6.17.0-1017-oem`). The HWE kernel
  also works for hibernation; OEM is recommended for unrelated camera
  fixes (Dell KB 000444502).
- Filesystem: ext4 on `/dev/nvme0n1p8` (root). **Btrfs and ZFS root need
  a different recipe** — they don't support `resume_offset` the same way.
  Use a swap *partition* on those filesystems, or read the kernel docs.
- Secure Boot: works either enabled or disabled; the kernel and shim ship
  signed.

## Configuration

### 1. Swapfile and resume parameters

A 20 GB swapfile at `/swapfile`. Memory (the laptop has 16 GB RAM) is
fully covered with headroom for compressed image growth.

The resume path needs **two pieces of information** in the kernel command
line:

- `resume=/dev/nvme0n1p8` — the partition containing the swapfile
- `resume_offset=36112384` — the physical offset of the first extent of
  the swapfile within that partition (find yours with `filefrag -v`)

Full `GRUB_CMDLINE_LINUX_DEFAULT`:

```
quiet splash resume=/dev/nvme0n1p8 resume_offset=36112384 mem_sleep_default=deep i915.enable_psr=0 i915.enable_fbc=0
```

Notes on those last three:
- `mem_sleep_default=deep` is **inherited from old advice and ignored**
  by this hardware. `cat /sys/power/mem_sleep` returns only `[s2idle]` —
  the platform doesn't expose S3 to the kernel. Harmless, kept for
  documentation.
- `i915.enable_psr=0 i915.enable_fbc=0` are unrelated workarounds for
  display flicker; included only so the full line is reproducible.

### 2. Drop-in: `sleep.conf`

`/etc/systemd/sleep.conf.d/hibernate-enable.conf`:

```ini
[Sleep]
AllowHibernation=yes
HibernateMode=shutdown
HibernateDelaySec=30min
```

`HibernateMode=shutdown` selects the "shutdown" method in `/sys/power/disk`
(rather than `[platform]` which goes through ACPI's S4). On this laptop,
both work, but `shutdown` avoids one Dell-specific S4 path that has had
firmware regressions.

`HibernateDelaySec=30min` controls how long `suspend-then-hibernate` waits
in suspend before flipping to hibernate.

### 3. Drop-in: `logind.conf`

`/etc/systemd/logind.conf.d/lid.conf`:

```ini
[Login]
HandleLidSwitch=hibernate
HandleLidSwitchExternalPower=suspend-then-hibernate
IdleAction=ignore
IdleActionSec=30min
```

`IdleAction=ignore` means `logind` doesn't trigger anything on idle —
GNOME power settings still apply, but logind won't fight with them.

### 4. Override: `systemd-hibernate.service`

`/etc/systemd/system/systemd-hibernate.service.d/override.conf`:

```ini
[Service]
ExecStart=
ExecStart=/bin/sh -c 'run-parts --arg=pre --arg=hibernate /usr/lib/systemd/system-sleep; echo shutdown > /sys/power/disk; echo disk > /sys/power/state; run-parts --arg=post --arg=hibernate /usr/lib/systemd/system-sleep'
```

This bypasses the standard `systemd-sleep` handler and writes to
`/sys/power` directly, while still running the pre/post hibernate hooks
in `/usr/lib/systemd/system-sleep/`.

**Why bother?** Two reasons:

1. Older versions of `systemd-sleep` had race conditions where pre-sleep
   hooks didn't always run before the actual hibernation. Direct kernel
   interface skips the wrapper entirely.
2. Writing `shutdown` to `/sys/power/disk` *before* writing to
   `/sys/power/state` makes the method explicit, independent of what
   `HibernateMode=` happens to be set to or whether systemd respects it
   in this code path.

If you're risk-averse, you can leave the override out and trust
`systemd-hibernate` — it should work for most people. The override is
hardening, not necessity.

### 5. Apply

```bash
sudo update-grub
sudo update-initramfs -u
sudo systemctl daemon-reload
sudo systemctl restart systemd-logind
```

### 6. Test

```bash
sudo systemctl hibernate -i
```

The screen should go dark, the machine should fully power off (no fan,
no LEDs apart from charging), and on power button it should boot
straight back into your session in 15–25 seconds.

## Reproducible recipe

See [`setup-hibernate.sh`](setup-hibernate.sh) for an idempotent script
that does steps 1–5 above. Read it before running. It will create a 20 GB
swapfile (configurable via `SWAP_SIZE_GB=10 ./setup-hibernate.sh`) and
write the four config files.

## Lessons from a real overnight failure (2026-05-05)

I left the laptop unplugged overnight expecting it to hibernate when the
battery got low. It didn't. In the morning the machine was completely off
and the previous boot was logged as a `crash`.

What actually happened, reconstructed from the journal and `UPower`
history (`/var/lib/upower/history-charge-*.dat`):

- 21:21 — lid closed → hibernate succeeded (battery 65%)
- 21:27 — `Lid opened` event fired in `systemd-logind` despite the lid
  not being touched. The 9320's magnetic lid sensor jitters under some
  conditions; resume happened 6 minutes after hibernate
- 22:00 → 23:31 — battery drained from 64% to 1% in under 2 hours
  (~30%/h). This is **system-awake drain**, not s2idle
- 23:31 → battery 0, ungraceful shutdown

GNOME's `idle-hibernate` should have triggered around 22:20 (1200 s of
idle). It didn't. Forensic clue from the journal at 22:09:

```
gnome-shell: Window manager warning: last_user_time (51581013) is
greater than comparison timestamp (51580977). Buggy client sending
inaccurate timestamps in messages such as _NET_ACTIVE_WINDOW.
```

A client was sending `_NET_ACTIVE_WINDOW` events with timestamps from
the future, which can confuse Mutter's idle tracker into thinking the
user is active forever. The most likely culprit was a snap Electron app
(WhatsApp Desktop, opened minutes before).

**Lessons applied:**

- Don't trust GNOME's idle-hibernate alone. The reliable trigger on this
  laptop is **lid-close**.
- When debugging "why didn't it sleep" — check
  `/var/lib/upower/history-charge-*.dat` *first*, before hypothesising
  driver freezes or kernel panics. Drain rate immediately tells you
  whether the system was asleep (1–5%/h) or awake (>20%/h).
- Useful commands for live debugging:
  ```bash
  systemd-inhibit --list                    # who's blocking sleep
  gdbus call --session --dest org.gnome.Mutter.IdleMonitor \
    --object-path /org/gnome/Mutter/IdleMonitor/Core \
    --method org.gnome.Mutter.IdleMonitor.GetIdletime
  wmctrl -lp                                # X window IDs ↔ PIDs
  ```

## Removing the setup

```bash
sudo rm /etc/systemd/sleep.conf.d/hibernate-enable.conf
sudo rm /etc/systemd/logind.conf.d/lid.conf
sudo rm -rf /etc/systemd/system/systemd-hibernate.service.d/
sudo systemctl daemon-reload
sudo systemctl restart systemd-logind
# Edit /etc/default/grub to remove resume= and resume_offset= from
# GRUB_CMDLINE_LINUX_DEFAULT, then:
sudo update-grub
sudo update-initramfs -u
# Optionally remove the swapfile:
sudo swapoff /swapfile
sudo sed -i '/\/swapfile/d' /etc/fstab
sudo rm /swapfile
```

## Related upstream issues

- **[LP #2150370](https://bugs.launchpad.net/ubuntu/+source/linux-oem-6.17/+bug/2150370)** —
  IPU6 camera unrecoverable after hibernation (this laptop)
- [Dell KB 000444502](https://www.dell.com/support/kbdoc/en-us/000444502/camera-not-functioning-in-ubuntu-24-04-after-kernel-update) —
  Dell's recommended OEM kernel for IPU6 fixes (unrelated to hibernation)

## Licence

CC BY 4.0 — see [LICENSE](LICENSE).
