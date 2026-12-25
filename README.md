# galaxybook4-camera-fix

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.webp">
    <img src="docs/hero-light.webp" alt="galaxybook4-camera-fix: the built-in camera of the Galaxy Book4 Ultra on Linux, 1080p at 30 frames per second and the right way up" width="100%">
  </picture>
</p>

[![Samsung Galaxy Book4 Ultra, model 960XGL](https://img.shields.io/badge/Galaxy%20Book4%20Ultra-960XGL-1428a0?logo=samsung&logoColor=white)](#requirements)
[![Linux kernel 6.12 or later](https://img.shields.io/badge/Linux%20kernel-6.12%2B-f5a800?logo=linux&logoColor=white)](#requirements)
[![Fedora, Debian, Ubuntu, Arch and openSUSE](https://img.shields.io/badge/distributions-Fedora%20%7C%20Debian%20%7C%20Ubuntu%20%7C%20Arch%20%7C%20openSUSE-lightgrey)](#install)
[![License: GPL-2.0](https://img.shields.io/badge/license-GPL--2.0-blue)](LICENSE)

Makes the built-in camera of the Samsung Galaxy Book4 Ultra work on Linux:
1080p at 30 frames per second, the right way up, with calibrated colours.

It installs with one script and works on the distribution's own kernel,
libcamera and PipeWire. None of their packages is replaced.

Project page: https://cir0cuit.dev/galaxybook4-linux

## Requirements

- Samsung Galaxy Book4 Ultra (model 960XGL). The installer checks the model
  and stops on any other computer; see [Other models](#other-models).
- Kernel 6.12 or later.
- libcamera 0.7 or later. With 0.4 to 0.6 the installer sets up the driver
  only: the colours are not calibrated, and sizes below 1080p show only the
  middle of the picture. Older versions, such as the one in Ubuntu 24.04, do
  not support this camera.
- PipeWire with WirePlumber (the default on current distributions).

## Install

Fedora:

```
sudo dnf install -y git && git clone https://github.com/Cir0cuit/galaxybook4-camera-fix.git && cd galaxybook4-camera-fix && sudo ./install.sh
```

Debian / Ubuntu:

```
sudo apt-get install -y git && git clone https://github.com/Cir0cuit/galaxybook4-camera-fix.git && cd galaxybook4-camera-fix && sudo ./install.sh
```

Arch Linux:

```
sudo pacman -S --needed git && git clone https://github.com/Cir0cuit/galaxybook4-camera-fix.git && cd galaxybook4-camera-fix && sudo ./install.sh
```

openSUSE:

```
sudo zypper install -y git && git clone https://github.com/Cir0cuit/galaxybook4-camera-fix.git && cd galaxybook4-camera-fix && sudo ./install.sh
```

The installer installs DKMS, the kernel headers and the libcamera plugin of
PipeWire if they are missing, and builds the driver. Reboot when it finishes.
Keep the directory: the script in it also checks, updates and removes the fix.
The commands below expect it in your home directory.

With Secure Boot enabled, DKMS signs the driver with its own key. If that key
is not enrolled yet, the installer starts the enrollment: choose a one-time
password, reboot, and confirm the key in the blue MOK Manager screen with the
same password.

To update:

```
cd ~/galaxybook4-camera-fix && git pull && sudo ./install.sh
```

Run the installer again also after libcamera is upgraded from a version before
0.7: only then are the colours and the processing of the picture set up.

## Applications

This camera is available through PipeWire, not as a `/dev/video` device.
Applications that use PipeWire show one camera, "Built-in Front Camera". Some
have to be told to use it:

**Chrome, Brave, Edge, Vivaldi and other Chromium browsers** list 48 cameras
called "ipu6" without this setting, and none of them gives a picture:

1. Open `chrome://flags/#enable-webrtc-pipewire-camera`.
2. Set *PipeWire Camera support* to *Enabled*.
3. Click *Relaunch*, and allow the camera when the desktop asks.

**Firefox** on Fedora needs no change. On other distributions open
`about:config`, set `media.webrtc.camera.allow-pipewire` to `true` and restart
Firefox.

**Discord, Slack, Teams for Linux and other Electron applications** need to be
started with this option:

```
discord --enable-features=WebRtcPipeWireCamera
```

If the application is already started with an `--enable-features` option, add
the name to it after a comma, because only the last such option counts. To keep
the setting, add the option to the `Exec=` line of a copy of the application's
`.desktop` file in `~/.local/share/applications`. Discord from Flathub reads
options from `~/.var/app/com.discordapp.Discord/config/discord-flags.conf`.
Signal from Flathub needs no change.

**OBS Studio**: add the source *Video Capture Device (PipeWire)*.

**GNOME Camera** needs no change. **Kamoso** also lists the 48 "ipu6" devices:
choose "Built-in Front Camera". If either of them opens without a picture,
close it and open it again; that is a fault of GStreamer, which both use.

**Zoom**: join the meeting in one of the browsers above.

**Programs that only open `/dev/video` devices**, such as Telegram Desktop,
do not find the camera. For some of them the wrapper of PipeWire helps, which
offers the camera to one program in RGB formats:

```
pw-v4l2 PROGRAM
```

It is in the package `pipewire-v4l2`, on openSUSE in `pipewire-tools`.

In a dim room the picture needs a few seconds to reach its full brightness.

## Check

```
cd ~/galaxybook4-camera-fix && ./install.sh --status
```

It reports the model, whether the fix is installed, which driver runs the
sensor, and whether PipeWire offers the camera to applications.

If the picture stays black, the camera and the microphone may be blocked in the
firmware. On kernel 6.15 or later `--status` shows this, and Fn+F10 switches the
block on and off. Older kernels have no driver for that key.

## The problem

- **The sensor is not detected.** The laptop runs its OV02C10 camera sensor
  with a 26 MHz clock. The driver in the kernel supports 19.2 MHz only and
  stops with `external clock 26000000 is not supported`.
- **The picture is upside down.** The sensor is mounted upside down, and the
  firmware does not say so.
- **The camera stops after one frame.** libcamera processes the picture on
  the GPU by default, which fails with the NVIDIA driver. On the CPU it works,
  but smaller sizes show only the middle of the picture.
- **Glitches appear where something moves.** They are parts of older pictures.
  The Intel graphics and the processor cache do not see each other's changes to
  a picture, and neither libcamera nor GStreamer takes care of that.
- **The picture turns upside down during use.** That happens when another
  program looks for cameras through libcamera.
- **Kamoso shows no picture** until another application uses the camera too.
- **The picture is flat and greenish.** libcamera has no colour calibration
  for this sensor.

## The fix

- `kernel/` is the kernel's own OV02C10 driver with support for the 26 MHz
  clock, which turns the picture the right way up by itself. DKMS rebuilds it
  for every new kernel.
  `/etc/modprobe.d/galaxybook4-camera-fix.conf` loads it in place of the
  kernel's driver, which is still used when this one is missing.
- `tuning/` is the colour calibration, installed in `/etc/libcamera/ipa`.
- `/etc/systemd/user/wireplumber.service.d/galaxybook4-camera-fix.conf` moves
  the processing of the picture to the Intel graphics. It runs in WirePlumber,
  the service that offers the camera to applications.
- `helper/` is a small library for that processing. It clears finished pictures
  from the processor cache, and keeps the middle of the picture in 4:3 sizes,
  where libcamera cuts it off on one side. It is installed in
  `/usr/local/lib/galaxybook4-camera-fix`.
- `/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-camera-fix.conf` pauses
  the camera when no application uses it, which Kamoso needs.
- `/etc/environment.d/60-galaxybook4-camera-fix.conf` and
  `/etc/profile.d/galaxybook4-camera-fix.sh` set `GST_DISABLE_UDMABUF=1`, so
  that GStreamer copies pictures to the graphics instead of sharing memory with
  it. This applies to the other GStreamer applications of the session too.
- `/etc/libcamera/configuration.yaml` selects processing on the CPU for
  programs that use libcamera without PipeWire. A file that was there before is
  not changed.

If you change one of the installed files, the next run of the installer moves
your version to `/var/lib/galaxybook4-camera-fix/backup`.

Other instructions for this camera install a DKMS module called `ov02c10`, a
file `/usr/share/libcamera/ipa/simple/ov02c10.yaml` or a WirePlumber rule
`52-disable-libcamera-node`. The installer moves them to
`/var/lib/galaxybook4-camera-fix/backup`: the module competes for the sensor,
the file would be in use again after an uninstall, and the rule hides the
camera from applications.

## Other models

Other Galaxy Book models use the same sensor, but none have been tested.
`sudo ./install.sh --force` installs the fix on them. If the picture is upside
down there, create `/etc/modprobe.d/ov02c10-rotation.conf` with this line and
reboot:

```
options ov02c10-galaxybook rotation=180
```

If you try this on another model, a report of the result, working or not, is
welcome in the issues on GitHub, together with the output of
`cat /sys/class/dmi/id/product_name`.

## Uninstall

```
cd ~/galaxybook4-camera-fix && sudo ./install.sh --uninstall
```

Reboot afterwards. Files of an earlier camera setup are not put back; they stay
in `/var/lib/galaxybook4-camera-fix/backup`.

## Limitations

- Verified on one Galaxy Book4 Ultra, on Fedora 45 with kernel 7.3 and
  libcamera 0.7.2. On Arch Linux, Ubuntu 26.04, Debian 13 and openSUSE
  Tumbleweed the installer and the build of the driver were tested in
  containers, not on the laptop.
- Debian 13 has libcamera 0.4 and gets the driver only, see
  [Requirements](#requirements).
- 4:3 sizes, such as 640x480, show the full height and the middle three
  quarters of the width.

## License

Everything is licensed under the GNU General Public License version 2
(`LICENSE`), except the colour calibration, which is under CC0 1.0. Credits and
sources are listed in `NOTICE`.
