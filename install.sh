#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Make the camera of the Samsung Galaxy Book4 Ultra work on Linux.
#
# Builds the sensor driver in kernel/ with DKMS, so that it is rebuilt for
# every new kernel, and installs the colour tuning for libcamera.
#
# Usage: sudo ./install.sh [--force] | --uninstall | --status
#   --force      install on a model other than the one this was verified on (960XGL)
#   --uninstall  remove the driver and the tuning
#   --status     show whether the fix is installed and applications can use the camera
#
# Works on Fedora, Debian / Ubuntu, Arch Linux and openSUSE.

set -euo pipefail
# dkms and ldconfig are not in the PATH of a normal user everywhere.
PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin

NAME=galaxybook4-camera-fix
MODULE=ov02c10-galaxybook
SENSOR=OVTI02C1
TESTED_MODEL=960XGL

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
KVER=$(uname -r)
MODPROBE_CONF=/etc/modprobe.d/$NAME.conf
BACKUP=/var/lib/$NAME/backup
# libcamera reads the tuning from "simple" up to 0.7 and from "softisp" since 0.8.
TUNING_DIRS=(/etc/libcamera/ipa/simple /etc/libcamera/ipa/softisp)
LIBCAMERA_CONF=/etc/libcamera/configuration.yaml
SERVICE_CONF=/etc/systemd/user/wireplumber.service.d/$NAME.conf
RULES_CONF=/etc/wireplumber/wireplumber.conf.d/60-$NAME.conf
ENVIRONMENT_CONF=/etc/environment.d/60-$NAME.conf
PROFILE_CONF=/etc/profile.d/$NAME.sh
HELPER=/usr/local/lib/$NAME/camera-helper.so
MESA_EGL=/usr/share/glvnd/egl_vendor.d/50_mesa.json

die() { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }
info() { echo "==> $*"; }

# --- hardware ---------------------------------------------------------------

model() { cat /sys/class/dmi/id/product_name 2>/dev/null || echo unknown; }

# The I2C device of the sensor. The firmware can list sensors that are not
# there; only a present one gets an I2C device.
sensor_device() {
	local d
	for d in /sys/bus/i2c/devices/i2c-"$SENSOR":*; do
		[ -e "$d" ] && { echo "$d"; return; }
	done
	return 0
}

# The kernel driver attached to the sensor, or nothing.
sensor_driver() {
	local d
	d=$(sensor_device)
	[ -n "$d" ] && [ -e "$d/driver" ] && basename "$(readlink -f "$d/driver")"
	return 0
}

# --- libcamera and PipeWire -------------------------------------------------

# Version of the installed libcamera library, such as 0.7.
libcamera_version() {
	{ ldconfig -p 2> /dev/null || true; } |
		sed -n -E 's/^\s*libcamera\.so\.([0-9]+\.[0-9]+) .*/\1/p' | sort -V | tail -n 1
}

# True when version $1 is $2 or later.
version_at_least() {
	[ -n "$1" ] && [ "$(printf '%s\n' "$2" "$1" | sort -V | head -n 1)" = "$2" ]
}

# The tuning needs libcamera 0.7: older versions do not know "Adjust".
tuning_supported() { version_at_least "$(libcamera_version)" 0.7; }

pipewire_plugin_present() {
	local f
	for f in /usr/lib*/spa-0.2/libcamera/libspa-libcamera.so \
		/usr/lib/*/spa-0.2/libcamera/libspa-libcamera.so; do
		[ -e "$f" ] && return 0
	done
	return 1
}

# --- distribution -----------------------------------------------------------

distro_family() {
	local id like word
	# shellcheck disable=SC1091
	id=$(. /etc/os-release 2> /dev/null && echo "${ID:-}")
	# shellcheck disable=SC1091
	like=$(. /etc/os-release 2> /dev/null && echo "${ID_LIKE:-}")
	for word in $id $like; do
		case $word in
		fedora | rhel | centos) echo fedora; return ;;
		debian | ubuntu) echo debian; return ;;
		arch) echo arch; return ;;
		opensuse* | suse | sles) echo suse; return ;;
		esac
	done
	echo unknown
}

headers_present() { [ -e "/lib/modules/$KVER/build/Makefile" ]; }

# Debian and Ubuntu install the headers of a new kernel only when the header
# meta package is installed. List the one for each installed kernel meta
# package, so that the module is also built for future kernels.
debian_header_metas() {
	local pkg suffix
	# shellcheck disable=SC2016 # dpkg-query format, not shell
	dpkg-query -W -f '${Package} ${db:Status-Abbrev}\n' 'linux-image-*' 2>/dev/null |
		awk '$2 ~ /^ii/ { print $1 }' |
		while read -r pkg; do
			suffix=${pkg#linux-image-}
			case $suffix in
			[0-9]* | *-dbg* | *unsigned*) continue ;;
			esac
			echo "linux-headers-$suffix"
		done
}

debian_missing_header_metas() {
	local pkg
	for pkg in $(debian_header_metas); do
		dpkg-query -W -f '${db:Status-Abbrev}' "$pkg" 2> /dev/null | grep -q '^ii' || echo "$pkg"
	done
}

arch_kernel_package() {
	if [ -r "/usr/lib/modules/$KVER/pkgbase" ]; then
		tr -d ' \n' < "/usr/lib/modules/$KVER/pkgbase"
	else
		echo linux
	fi
}

camera_packages() {
	case $1 in
	fedora) echo pipewire-plugin-libcamera libcamera-ipa ;;
	debian) echo libspa-0.2-libcamera libcamera-ipa ;;
	arch) echo pipewire-libcamera libcamera-ipa ;;
	suse) echo pipewire-spa-plugins-0_2 libcamera-ipa ;;
	esac
}

can_compile() { echo '#include <dlfcn.h>' | gcc -fsyntax-only -x c - 2> /dev/null; }

compiler_packages() {
	case $1 in
	fedora | suse) echo gcc glibc-devel ;;
	debian) echo gcc libc6-dev ;;
	arch) echo gcc glibc ;;
	esac
}

install_dependencies() {
	local family pkgs=() metas=() compiler=() build=1
	command -v dkms > /dev/null && headers_present && build=0
	family=$(distro_family)
	[ "$family" = debian ] && mapfile -t metas < <(debian_missing_header_metas)
	can_compile || read -r -a compiler <<< "$(compiler_packages "$family")"
	if [ "$build" = 0 ] && [ "${#metas[@]}" = 0 ] && [ "${#compiler[@]}" = 0 ] &&
		pipewire_plugin_present; then
		return 0
	fi
	pipewire_plugin_present || read -r -a pkgs <<< "$(camera_packages "$family")"
	pkgs+=("${compiler[@]}")
	case $family in
	fedora)
		[ "$build" = 1 ] && pkgs+=(dkms "kernel-devel-$KVER" make gcc)
		info "installing ${pkgs[*]}"
		dnf install -y "${pkgs[@]}" || true
		;;
	debian)
		[ "$build" = 1 ] && pkgs+=(dkms "linux-headers-$KVER")
		pkgs+=("${metas[@]}")
		info "installing ${pkgs[*]}"
		apt-get update || true
		DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}" || true
		;;
	arch)
		[ "$build" = 1 ] && pkgs+=(dkms "$(arch_kernel_package)-headers")
		info "installing ${pkgs[*]}"
		pacman -S --needed --noconfirm "${pkgs[@]}" || true
		;;
	suse)
		[ "$build" = 1 ] && pkgs+=(dkms "kernel-${KVER##*-}-devel")
		info "installing ${pkgs[*]}"
		zypper --non-interactive install "${pkgs[@]}" || true
		;;
	*)
		[ "$build" = 1 ] &&
			die "unknown distribution. Install dkms and the kernel headers for $KVER, then run this script again."
		;;
	esac
	headers_present || die "the kernel headers for the running kernel $KVER could not be installed.
       Usually the repositories have moved on to a newer kernel: update the whole
       system, reboot into the new kernel and run this script again."
	command -v dkms > /dev/null || die "dkms could not be installed"
	pipewire_plugin_present ||
		warn "the libcamera plugin of PipeWire is not installed; applications find the camera only with it."
}

# --- DKMS -------------------------------------------------------------------

dkms_setting() { sed -n "s/^$1=\"\(.*\)\"\$/\1/p" "$REPO/kernel/dkms.conf"; }

package_version() { dkms_setting PACKAGE_VERSION; }

# The versions of this project that DKMS knows, one per line. Handles both
# "name/version, ..." (DKMS 3) and "name, version, ..." (DKMS 2).
dkms_versions() {
	command -v dkms > /dev/null || return 0
	dkms status -m "$NAME" 2> /dev/null |
		sed -n -E "s#^$NAME(/|, )([^,: ]+).*#\\2#p" | sort -u
}

remove_dkms() {
	local v rc=0
	for v in $(dkms_versions); do
		info "removing $NAME/$v from DKMS"
		# DKMS cannot remove a module without its source.
		[ -d "/usr/src/$NAME-$v" ] || copy_kernel_sources "/usr/src/$NAME-$v"
		if dkms remove -m "$NAME" -v "$v" --all; then
			rm -rf "/usr/src/$NAME-$v"
		else
			warn "dkms remove $NAME/$v failed"
			rc=1
		fi
	done
	return "$rc"
}

copy_kernel_sources() {
	install -d -m 0755 "$1"
	install -m 0644 "$REPO/kernel/ov02c10-galaxybook.c" "$REPO/kernel/Kbuild" \
		"$REPO/kernel/Makefile" "$REPO/kernel/dkms.conf" "$1/"
}

# Build the driver in a temporary DKMS tree, so that a failure leaves an
# installed version as it is.
test_build() {
	local ver=$1 tmp rc=0 log
	tmp=$(mktemp -d)
	mkdir "$tmp/src" "$tmp/tree"
	copy_kernel_sources "$tmp/src/$NAME-$ver"
	info "building $NAME/$ver for kernel $KVER"
	{
		dkms add --sourcetree "$tmp/src" --dkmstree "$tmp/tree" -m "$NAME" -v "$ver" &&
			dkms build --sourcetree "$tmp/src" --dkmstree "$tmp/tree" -m "$NAME" -v "$ver" -k "$KVER"
	} > "$tmp/log" 2>&1 || rc=$?
	if [ "$rc" != 0 ]; then
		log=$tmp/tree/$NAME/$ver/build/make.log
		[ -e "$log" ] || log=$tmp/log
		tail -n 20 "$log" >&2
		rm -rf "$tmp"
		[ "$rc" = 77 ] && die "the kernel $KVER lacks an option this driver needs (see kernel/dkms.conf); nothing was changed"
		die "building the driver failed (see above); nothing was changed"
	fi
	rm -rf "$tmp"
}

# The helper for the picture processing, see helper/camera-helper.c.
build_helper() {
	WORK=$(mktemp -d)
	trap 'rm -rf "$WORK"' EXIT
	gcc -O2 -fPIC -shared -fvisibility=hidden -o "$WORK/camera-helper.so" \
		"$REPO/helper/camera-helper.c" -ldl -lpthread ||
		die "building helper/camera-helper.c failed (see above); nothing was changed"
}

# Kernels that are installed, not only a folder left behind by a removed one.
installed_kernels() {
	local k
	for k in /lib/modules/*/; do
		k=$(basename "$k")
		if [ -e "/lib/modules/$k/vmlinuz" ] || [ -e "/boot/vmlinuz-$k" ] || [ "$k" = "$KVER" ]; then
			echo "$k"
		fi
	done
}

# False for a kernel that dkms.conf excludes; the driver is never built for it.
kernel_supported() {
	local min opts opt config=/lib/modules/$1/build/.config
	min=$(dkms_setting BUILD_EXCLUSIVE_KERNEL_MIN)
	version_at_least "$1" "$min" || return 1
	[ -r "$config" ] || return 0
	opts=$(dkms_setting BUILD_EXCLUSIVE_CONFIG)
	for opt in $opts; do
		grep -q "^$opt=[ym]" "$config" || return 1
	done
}

module_file() { find "/lib/modules/$1/" -name "$MODULE.ko*" -print -quit 2> /dev/null; }

# True when this driver is installed for all kernels that have headers. A new
# installation would only repeat it, and on some systems every initramfs.
driver_current() {
	local src=/usr/src/$NAME-$1 f k
	[ "$(dkms_versions)" = "$1" ] || return 1
	for f in ov02c10-galaxybook.c Kbuild Makefile dkms.conf; do
		same_file "$REPO/kernel/$f" "$src/$f" 2> /dev/null || return 1
	done
	for k in $(installed_kernels); do
		[ -e "/lib/modules/$k/build/Makefile" ] || continue
		kernel_supported "$k" || continue
		[ -n "$(module_file "$k")" ] || return 1
	done
}

install_dkms() {
	local ver=$1 src=/usr/src/$NAME-$1 k
	if driver_current "$ver"; then
		info "the driver $NAME/$ver is installed already"
		return 0
	fi
	test_build "$ver"
	remove_dkms || die "the installed driver could not be removed (see above)"
	copy_kernel_sources "$src"

	dkms add -m "$NAME" -v "$ver"
	info "installing $NAME/$ver for kernel $KVER"
	if ! dkms install -m "$NAME" -v "$ver" -k "$KVER"; then
		remove_dkms || true
		die "DKMS could not install the driver (see above)"
	fi

	# Also build for the other installed kernels that have headers.
	for k in $(installed_kernels); do
		[ "$k" != "$KVER" ] || continue
		kernel_supported "$k" || continue
		if [ ! -e "/lib/modules/$k/build/Makefile" ]; then
			warn "the headers of the installed kernel $k are missing. The camera does not work"
			warn "with it until you install them and run this script again."
			continue
		fi
		info "building $NAME/$ver for the installed kernel $k"
		dkms install -m "$NAME" -v "$ver" -k "$k" ||
			warn "could not build the module for kernel $k; it is only needed if you boot that kernel"
	done
}

# --- Secure Boot ------------------------------------------------------------

secure_boot_enabled() {
	command -v mokutil > /dev/null || return 1
	mokutil --sb-state 2> /dev/null | grep -q 'SecureBoot enabled'
}

# With Secure Boot on, the kernel only loads modules signed by a key it
# trusts. DKMS signs the module with its own key, which has to be enrolled
# once. Returns 0 when the module can be loaded now.
signing_certificate() {
	local cert
	# generate_mok creates nothing when the key exists, and prints its path.
	cert=$(dkms generate_mok 2> /dev/null | sed -n 's/^Public certificate (MOK): *//p' | tail -n 1)
	if [ -z "$cert" ]; then
		cert=$(cat /etc/dkms/framework.conf /etc/dkms/framework.conf.d/*.conf 2> /dev/null |
			sed -n -E 's/^[[:space:]]*mok_certificate=["'\'']?([^"'\'']+).*/\1/p' | tail -n 1)
	fi
	if [ -z "$cert" ] && grep -qiE '^ID(_LIKE)?=.*ubuntu' /etc/os-release; then
		cert=/var/lib/shim-signed/mok/MOK.der
	fi
	echo "${cert:-/var/lib/dkms/mok.pub}"
}

check_signing_key() {
	local cert out
	secure_boot_enabled || return 0
	cert=$(signing_certificate)
	[ -r "$cert" ] || {
		warn "Secure Boot is enabled, but the DKMS signing certificate $cert does not exist."
		return 1
	}
	out=$(mokutil --test-key "$cert" 2>&1 || true)
	case $out in
	*"already enrolled"*) return 0 ;;
	*"enrollment request"*) ;;
	*)
		info "Secure Boot is enabled and the DKMS signing key is not enrolled yet."
		info "mokutil now asks for a one-time password."
		mokutil --import "$cert" ||
			die "mokutil --import failed. Run 'sudo mokutil --import $cert' yourself, then reboot."
		;;
	esac
	info "Reboot to finish. The blue MOK manager screen appears: choose"
	info "Enroll MOK -> Continue -> Yes, enter the password and reboot."
	return 1
}

# --- earlier workarounds ----------------------------------------------------

# True when a package of the distribution owns the file.
packaged() {
	if command -v rpm > /dev/null && rpm -qf "$1" > /dev/null 2>&1; then return 0; fi
	if command -v dpkg > /dev/null && dpkg -S "$1" > /dev/null 2>&1; then return 0; fi
	if command -v pacman > /dev/null && pacman -Qo "$1" > /dev/null 2>&1; then return 0; fi
	return 1
}

# Move a file into the backup, keeping its path. Files backed up earlier are
# not overwritten.
backup_file() {
	local dest=$BACKUP$1
	[ -e "$dest" ] && dest=$dest.$(date +%Y%m%d%H%M%S)
	install -d -m 0755 "$(dirname "$dest")"
	mv "$1" "$dest"
	info "moved $1 to $dest"
}

# Other instructions for this camera install a changed copy of the kernel's
# driver as the DKMS package "ov02c10", which competes for the sensor, a
# tuning file next to those of the distribution, which is in use again after
# an uninstall, and a WirePlumber rule that hides the camera of libcamera.
remove_previous() {
	local v f dest
	for v in $(dkms status -m ov02c10 2> /dev/null |
		sed -n -E 's#^ov02c10(/|, )([^,: ]+).*#\2#p' | sort -u); do
		info "removing the earlier driver ov02c10/$v from DKMS"
		if [ -d "/usr/src/ov02c10-$v" ]; then
			dest=$BACKUP/usr/src/ov02c10-$v
			[ -e "$dest" ] && dest=$dest.$(date +%Y%m%d%H%M%S)
			install -d -m 0755 "$BACKUP/usr/src"
			cp -a "/usr/src/ov02c10-$v" "$dest"
			info "saved its source in $dest"
		fi
		if dkms remove -m ov02c10 -v "$v" --all; then
			rm -rf "/usr/src/ov02c10-$v"
		else
			warn "dkms remove ov02c10/$v failed; remove it by hand"
		fi
	done
	for f in /etc/wireplumber/wireplumber.conf.d/52-disable-libcamera-node.conf \
		/etc/wireplumber/main.lua.d/52-disable-libcamera-node.lua; do
		[ -e "$f" ] && backup_file "$f"
	done
	return 0
}

# --- configuration ----------------------------------------------------------

same_file() { [ "$(cat "$1")" = "$(cat "$2")" ]; }

# Install a file of this project. An existing one with other contents, changed
# by the user or installed by something else, goes to the backup.
install_own() {
	if [ -e "$2" ] && ! same_file "$1" "$2"; then
		backup_file "$2"
		info "if you had changed $2, add your changes again"
	fi
	install -D -m 0644 "$1" "$2"
	info "installed $2"
}

remove_own() {
	[ -e "$2" ] || return 0
	[[ $2 == *"$NAME"* ]] || grep -q "$NAME" "$2" || return 0
	if same_file "$1" "$2"; then rm -f "$2"; else backup_file "$2"; fi
}

install_config() {
	local dir f
	cat > "$MODPROBE_CONF" <<-EOF
		# Installed by $NAME. The kernel has a driver of its own for this
		# camera sensor, which does not support the clock of the Galaxy Book4 Ultra.
		# Load the driver of this project in its place, and the kernel's own only
		# when that one is missing or cannot be loaded.
		install ov02c10 /sbin/modprobe -q $MODULE || /sbin/modprobe --ignore-install ov02c10
	EOF
	chmod 0644 "$MODPROBE_CONF"
	info "installed $MODPROBE_CONF"
	install_own "$REPO/config/environment.conf" "$ENVIRONMENT_CONF"
	install_own "$REPO/config/profile.sh" "$PROFILE_CONF"

	if ! tuning_supported; then
		warn "the colour tuning and the processing settings need libcamera 0.7 or later"
		warn "(found: $(libcamera_version)). They are not installed. Run this script again"
		warn "after an upgrade of libcamera."
		return 0
	fi
	for dir in /usr/share/libcamera/ipa/simple /usr/share/libcamera/ipa/softisp; do
		f=$dir/ov02c10.yaml
		[ -e "$f" ] && ! packaged "$f" && backup_file "$f"
	done
	for dir in "${TUNING_DIRS[@]}"; do
		install_own "$REPO/tuning/ov02c10.yaml" "$dir/ov02c10.yaml"
	done
	install_libcamera_conf
	install_own "$REPO/config/wireplumber-rules.conf" "$RULES_CONF"
	if [ -e "$MESA_EGL" ]; then
		install -D -m 0755 "$WORK/camera-helper.so" "$HELPER"
		info "installed $HELPER"
		install_own "$REPO/config/wireplumber.service.conf" "$SERVICE_CONF"
	else
		warn "$MESA_EGL does not exist (Mesa is not installed?). The camera"
		warn "picture is processed on the CPU, which cuts it off at small sizes."
	fi
}

# libcamera processes the picture on the GPU by default, which fails with the
# NVIDIA driver of this laptop: the camera stops after the first frame. This is
# for programs that use libcamera without PipeWire; WirePlumber has SERVICE_CONF.
cpu_processing_set() {
	grep -Eq '^[[:space:]]*mode:[[:space:]]*"?cpu"?[[:space:]]*(#.*)?$' "$LIBCAMERA_CONF" 2> /dev/null
}

install_libcamera_conf() {
	if [ -e "$LIBCAMERA_CONF" ] && ! grep -q "$NAME" "$LIBCAMERA_CONF"; then
		cpu_processing_set && return 0
		warn "$LIBCAMERA_CONF exists and is left as it is. If the camera stops after"
		warn "the first frame, add 'mode: cpu' to its 'software_isp' section."
		return 0
	fi
	install_own "$REPO/config/configuration.yaml" "$LIBCAMERA_CONF"
}

remove_config() {
	local dir
	rm -f "$MODPROBE_CONF"
	remove_own "$REPO/config/configuration.yaml" "$LIBCAMERA_CONF"
	remove_own "$REPO/config/wireplumber.service.conf" "$SERVICE_CONF"
	remove_own "$REPO/config/wireplumber-rules.conf" "$RULES_CONF"
	remove_own "$REPO/config/environment.conf" "$ENVIRONMENT_CONF"
	remove_own "$REPO/config/profile.sh" "$PROFILE_CONF"
	rm -f "$HELPER"
	rmdir "$(dirname "$SERVICE_CONF")" "$(dirname "$HELPER")" 2> /dev/null || true
	for dir in "${TUNING_DIRS[@]}"; do
		remove_own "$REPO/tuning/ov02c10.yaml" "$dir/ov02c10.yaml"
		rmdir -p --ignore-fail-on-non-empty "$dir" 2> /dev/null || true
	done
}

# --- actions ----------------------------------------------------------------

# Whether PipeWire offers the camera to applications. PipeWire keeps a camera
# without any controls in its list, but connects no application to it.
pipewire_state() {
	local id
	if ! command -v pw-cli > /dev/null || ! pw-cli info 0 > /dev/null 2>&1; then
		echo "not checked (no PipeWire session for this user)"
		return
	fi
	id=$(pw-cli ls Node 2> /dev/null | awk '
		/^\tid / { id = $2; sub(",", "", id) }
		/node.name = "libcamera_input/ { print id; exit }')
	if [ -z "$id" ]; then
		echo "no, PipeWire does not list the camera"
	elif pw-cli enum-params "$id" PropInfo 2>&1 | grep -q 'Object:'; then
		echo yes
	else
		echo "no, the camera has no controls (see the tuning file)"
	fi
}

status() {
	local v drv lc f tuning='' blocked built=0 pid
	echo "model:             $(model)"
	v=$(dkms_versions | tr '\n' ' ')
	[ -n "$(module_file "$KVER")" ] && built=1
	if [ -n "$v" ] && [ "$built" = 0 ]; then
		echo "installed:         ${v}but not built for the running kernel $KVER;"
		echo "                   install its headers and run install.sh again"
	else
		echo "installed:         ${v:-no}"
	fi
	drv=$(sensor_driver)
	if [ -z "$(sensor_device)" ]; then
		echo "sensor driver:     no OV02C10 sensor found"
	elif [ "$drv" = "$MODULE" ]; then
		echo "sensor driver:     $drv"
	else
		echo "sensor driver:     ${drv:-none}$([ -n "$v" ] && [ "$built" = 1 ] && echo ' (reboot to switch to the installed driver)')"
	fi
	lc=$(libcamera_version)
	echo "libcamera:         ${lc:-not installed}"
	for f in /etc/libcamera/ipa/{simple,softisp}/ov02c10.yaml \
		/usr/share/libcamera/ipa/{simple,softisp}/ov02c10.yaml; do
		[ -e "$f" ] && tuning="$tuning $f"
	done
	echo "tuning:           ${tuning:- default of libcamera}"
	pid=$(pgrep -o -u "$(id -u)" -x wireplumber || true)
	if [ -e "$SERVICE_CONF" ] && [ ! -e "$HELPER" ]; then
		echo "processing:        Intel graphics, but $HELPER"
		echo "                   is missing; run install.sh again"
	elif [ -e "$SERVICE_CONF" ] && [ -n "$pid" ] &&
		! tr '\0' '\n' < "/proc/$pid/environ" 2> /dev/null | grep -qxF 'LIBCAMERA_SOFTISP_MODE=gpu'; then
		echo "processing:        Intel graphics after a reboot"
	elif [ -e "$SERVICE_CONF" ]; then
		echo "processing:        Intel graphics"
	else
		echo "processing:        $(cpu_processing_set && echo CPU || echo 'default of libcamera')"
	fi
	blocked=/sys/class/firmware-attributes/samsung-galaxybook/attributes/block_recording/current_value
	if [ -r "$blocked" ]; then
		echo "camera blocked:    $([ "$(cat "$blocked")" = 1 ] && echo 'yes, by the block_recording setting of the firmware' || echo no)"
	else
		echo "camera blocked:    unknown (needs the samsung-galaxybook driver of kernel 6.15 or later)"
	fi
	echo "usable by apps:    $(pipewire_state)"
}

uninstall() {
	local rc=0
	if ! command -v dkms > /dev/null && [ -d "/var/lib/dkms/$NAME" ]; then
		die "dkms is not installed, but its copy of the driver is. Install dkms, then run
       --uninstall again; nothing was changed"
	fi
	remove_dkms || rc=1
	remove_config
	[ "$rc" = 0 ] || die "the settings were removed, but not the driver (see above)"
	info "removed. The driver stays loaded until the next boot."
	if [ -d "$BACKUP" ]; then
		info "Replaced files are kept in $BACKUP"
	fi
}

install_fix() {
	local force=$1 ver min lc _

	if [ "$(model)" != "$TESTED_MODEL" ] && [ "$force" != 1 ]; then
		die "this was verified only on the Galaxy Book4 Ultra ($TESTED_MODEL), this machine is '$(model)'.
       See 'Other models' in the README, then run this script again with --force."
	fi
	[ -n "$(sensor_device)" ] || die "this machine has no OV02C10 camera sensor ($SENSOR)"
	[ -e /run/ostree-booted ] &&
		die "this is an image-based system (rpm-ostree); DKMS modules cannot be installed on it"
	ver=$(package_version)
	[ -n "$ver" ] || die "kernel/dkms.conf has no PACKAGE_VERSION"

	min=$(dkms_setting BUILD_EXCLUSIVE_KERNEL_MIN)
	version_at_least "$KVER" "$min" || die "kernel $min or later is needed, this is $KVER"

	install_dependencies
	lc=$(libcamera_version)
	[ -z "$lc" ] || version_at_least "$lc" 0.4 ||
		die "libcamera $lc does not support this camera; 0.4 or later is needed"
	# The earlier setup is removed only after the new driver has been built.
	build_helper
	install_dkms "$ver"
	remove_previous
	install_config

	if ! check_signing_key; then
		info "The driver is installed and is used once the key is enrolled."
		return 0
	fi

	if [ -n "$(sensor_driver)" ]; then
		info "done. Reboot, then check with ./install.sh --status"
		info "Chrome and some other applications need a setting for this camera: see"
		info "'Applications' in the README."
		return 0
	fi
	modprobe "$MODULE" || die "the driver was built but could not be loaded; check 'dmesg | tail'"
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		[ "$(sensor_driver)" = "$MODULE" ] && break
		sleep 0.5
	done
	if [ "$(sensor_driver)" = "$MODULE" ]; then
		info "done: the camera sensor is detected. Reboot before you open the camera in an"
		info "application, then check with ./install.sh --status"
		info "Chrome and some other applications need a setting for this camera: see"
		info "'Applications' in the README."
	else
		warn "the driver is loaded, but it did not detect the sensor."
		warn "Reboot, then check 'sudo dmesg | grep -i ov02c10'."
	fi
}

action=install
force=0
for arg in "$@"; do
	case $arg in
	--force) force=1 ;;
	--uninstall) action=uninstall ;;
	--status) action=status ;;
	-h | --help) sed -n '3,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) die "unknown option: $arg (see --help)" ;;
	esac
done

if [ "$action" = status ]; then
	status
	exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
	command -v sudo > /dev/null || die "run this script as root"
	exec sudo -- "$BASH" "$0" "$@"
fi

if [ "$action" = uninstall ]; then
	uninstall
else
	install_fix "$force"
fi
