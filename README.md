# Surface Book 2 on stock Ubuntu: touchscreen, cameras, Wi-Fi after sleep

Makes the parts of a Microsoft Surface Book 2 work that stock Ubuntu leaves broken. Ubuntu's own kernel stays in use, Secure Boot stays on, and the memory protection (IOMMU) stays on for every device.

> **Which version was tested:** the version tagged [`tested-sb2-13`](../../tree/tested-sb2-13) ran on real hardware. Since then `touch.sh`, `power-check.py` and `wifi-sleep-fix` were changed so that they can work on other machines. These changes passed tests on a simulated system, but have **not run on a Surface yet**. The code of the touch driver is unchanged.

| Part | Problem on stock Ubuntu 26.04 | What is here |
|---|---|---|
| Touchscreen | No driver in the kernel. The usual solution needs a different kernel that exempts touch from the IOMMU | [touch/](touch/): a patched `ipts` driver that works with the IOMMU on |
| Front and rear cameras | Ubuntu ships the `ipu3-imgu` driver unsigned, so Secure Boot blocks it | [camera/](camera/): signs Ubuntu's own driver after each kernel update |
| Wi-Fi after sleep | The Marvell 88W8897 chip stops responding | [wifi/](wifi/): unloads the Wi-Fi driver during sleep |
| Infrared camera | No app supports it | [camera/ir_capture.py](camera/ir_capture.py): takes still pictures |

## Who made this, and what was tested

**The analysis, the driver changes, the scripts and the documentation were done by Claude Opus 5.6, an AI model by Anthropic, working in Claude Code.** The owner of this repository directed the work and ran it on their own Surface Book 2. Anthropic does not maintain or endorse this repository.

The touch driver itself was not written from scratch. It is the `ipts` driver by Dorian Stoll and the [linux-surface](https://github.com/linux-surface) project, with [our changes](touch/our-changes.patch) on top.

**Confirmed working on this machine:**

| | |
|---|---|
| Model | Microsoft Surface Book 2, 13.5", Core i5-7300U, without NVIDIA graphics |
| System | Ubuntu 26.04.1 LTS, GNOME 50.1 on Wayland |
| Kernel | 7.0.0-56-generic, Ubuntu's own |
| Secure Boot | On |
| Tested | 23 to 25 December 2026 |

This is **one** machine. Nothing here has been tested on another one. No kernel developer has reviewed the driver changes. Read the code before you install it. Everything here comes without warranty and without a promise of support.

**Not tested:** other models, the pen, an external monitor or dock with touch on, a real kernel update with the automatic rebuild, and sleeping for a whole night. On other Surface models with the linux-surface kernel, docks [froze the PC while touch was on](https://github.com/linux-surface/linux-surface/issues/2161). Save your work before you try one.

## Will it work on my device?

| Device | Expectation |
|---|---|
| Surface Book 2 13.5", stock Ubuntu 26.04, kernel 7.0 | Should work, this is the tested combination |
| Surface Book 2 15", Surface Book 1, Surface Pro 4, 5 and 6, Surface Laptop 1 and 2 | Touch may work if `lspci -nn -d 8086:9d3e` finds the controller. Untested |
| Surface Pro 7, Surface Laptop 3 | No. The stock kernel does not support their touch controller (`8086:34e4`) |
| Newer models | No. They use a different touch system |
| Any device with a linux-surface kernel | Do not install. That kernel has its own touch driver |

## Touchscreen

### Before you start

Run these checks. They change nothing.

```sh
uname -r                                                       # 6.12 or newer, without "surface" in the name
lspci -nn -d 8086:9d3e                                         # must show "iTouch Controller"
cat /sys/bus/mei/devices/*-3e8d0870-*/../iommu_group/type      # must be DMA or DMA-FQ
mokutil --sb-state                                             # tells you whether Secure Boot is on
```

If the third command shows `identity` or nothing, the memory protection is off for the touch controller, and the driver refuses to start. That is intended. Remove `iommu=pt` or `intel_iommu=off` from your boot settings if they are there.

`touch.sh` checks all of this again and stops with an explanation before it changes anything.

### 1. Create a signing key

Secure Boot only loads drivers that are signed with a key your PC trusts. Skip this step if `/var/lib/shim-signed/mok/MOK.priv` already exists and is enrolled.

```sh
sudo update-secureboot-policy --new-key
sudo mokutil --timeout -1
sudo mokutil --import /var/lib/shim-signed/mok/MOK.der
sudo reboot
```

`mokutil` asks for a one-time password. Avoid the letters y and z, because the next screen uses a US keyboard layout. After the restart a blue screen appears: choose **Enroll MOK**, **Continue**, **Yes**, enter the password, then **Reboot**. "Continue boot" discards the request.

**Never share or upload `MOK.priv`.** Your PC trusts every driver signed with it.

With Secure Boot off, only the first command should be needed, because the scripts expect the key to exist. This case is untested.

### 2. Install the build tools

```sh
sudo apt install gcc make sbsigntool linux-headers-$(uname -r)
```

### 3. Try it first

```sh
cd touch
sudo ./touch.sh try     # builds the driver and starts touch until the next restart
sudo ./touch.sh stop    # ends the try
```

This installs nothing permanently. If the IOMMU blocks a single access, the driver is unloaded again.

Both `try` and `install` download [iptsd 3.1.2](https://github.com/linux-surface/iptsd/releases/tag/v3.1.2), the linux-surface program that turns the sensor data into touches, and check its checksum. Without internet, put `iptsd_3.1.2-1_amd64.deb` into the `touch` folder yourself.

### 4. Install

```sh
sudo ./touch.sh install
```

This builds the driver on your PC, signs it, installs `iptsd` with tight restrictions, and starts touch. It also adds a script that rebuilds the driver for each new kernel. Neither the driver nor `iptsd` gets updates from Ubuntu.

### 5. Check sleep and battery

```sh
./touch.sh power        # before a sleep
# close the lid for at least 10 minutes, on battery, then:
./touch.sh power        # after the sleep
```

After the sleep, both lines, `Sleep` and `Idle`, should say OK.

### Undo

```sh
sudo ./touch.sh remove
```

This removes only what `install` added. If `iptsd` was on your PC before, it stays.

If the PC does not start because of touch, press `e` in the boot menu, add `modprobe.blacklist=ipts` to the end of the line that starts with `linux`, and press Ctrl+X.

## Cameras

Only needed with Secure Boot on. This uses the same signing key as touch (step 1 above).

```sh
sudo apt install libcamera-tools v4l-utils
sudo install -m 755 camera/zz-sign-ipu3-imgu /etc/kernel/postinst.d/
sudo /etc/kernel/postinst.d/zz-sign-ipu3-imgu $(uname -r)
sudo reboot
cam -l                  # should list two cameras
```

Colours are slightly off. If the camera app says "No Camera Found", close it, run `systemctl --user restart wireplumber`, wait five seconds, and open it again.

Take pictures without an app (close the camera app first):

```sh
python3 camera/cam_capture.py front front.png
python3 camera/cam_capture.py rear rear.png --focus 400
python3 camera/ir_capture.py ir.png --gain 400
```

Linux cannot switch on the infrared light, so infrared pictures need another light source. No privacy light was seen for the infrared camera either: assume that nothing lights up while it records.

Undo:

```sh
sudo rm /etc/kernel/postinst.d/zz-sign-ipu3-imgu /lib/modules/*/updates/ipu3-imgu.ko
sudo depmod
```

## Wi-Fi after sleep

Install this only if your Wi-Fi is dead after sleep and you have the Marvell chip (`lspci -nn -d 11ab:2b38`).

```sh
sudo install -m 755 wifi/wifi-sleep-fix /usr/lib/systemd/system-sleep/
```

If Wi-Fi is already dead, switch the PC off completely (`systemctl poweroff`), wait ten seconds, and switch it on. A restart is not enough.

Undo: `sudo rm /usr/lib/systemd/system-sleep/wifi-sleep-fix`

## Why the touch driver works without an IOMMU exemption

The IOMMU limits each device to the memory it was given. The touch controller reads and writes memory directly, so its buffers must be registered with the IOMMU.

The upstream driver requests its buffers for the MEI *client* device. That is a software device without an IOMMU group, so nothing is registered, and the IOMMU blocks the controller (`DMAR: ... fault`). The usual way out is to exempt the controller from the IOMMU.

This version requests the buffers for the PCI device that actually does the transfer. The kernel then registers them properly, and no exemption is needed. If the protection is off, the driver refuses to start.

## Reporting results

Reports from other models are welcome, including failures. Please include the output of these commands. They leave out your computer name:

```sh
cat /sys/devices/virtual/dmi/id/product_name /sys/devices/virtual/dmi/id/product_sku
uname -r
lspci -nn -d 8086:9d3e
cat /sys/bus/mei/devices/*-3e8d0870-*/../iommu_group/type
journalctl -k -b -o cat | grep -E 'ipts|DMAR.*fault'
```

Do not post serial numbers, complete logs, or signing keys.

## Licence and credits

Everything in this repository is licensed under [GPL-2.0-or-later](LICENSE).

- **Dorian Stoll** and **Intel Corporation**: the `ipts` driver and its hardware definitions
- **Anthony Lee** and **Josh Spaulding**: fixes included in the upstream version used here
- **linux-surface**: the driver's home, and `iptsd`
- **Claude Opus 5.6 (Anthropic)**: the changes in `touch/our-changes.patch`, the scripts and the documentation

`touch/upstream/verify-source.sh` proves that the driver here is exactly the upstream version plus `our-changes.patch`.

Project number: P076
