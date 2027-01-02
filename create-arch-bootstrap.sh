#!/usr/bin/env bash

# Dependencies: curl tar gzip grep coreutils zstd sed
# Root rights are required
source settings.sh

check_command_available() {
	for cmd in "$@"; do
		if ! command -v "$cmd" >&-; then
			echo "$cmd is required!"
			exit 1
		fi
	done
}
check_command_available curl gzip grep sha256sum tar zstd sed

if [ $EUID != 0 ]; then
	echo "Root rights are required!"
	exit 1
fi

script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
bootstrap="${script_dir}"/root.x86_64

mount_chroot () {
	mount -o bind "${bootstrap}" "${bootstrap}"
	mount -t proc /proc "${bootstrap}"/proc
	mount -t sysfs sys "${bootstrap}"/sys
	mount -o bind /dev "${bootstrap}"/dev
	mount -o bind /dev/pts "${bootstrap}"/dev/pts
	mount -o bind /dev/shm "${bootstrap}"/dev/shm

	rm -f "${bootstrap}"/etc/resolv.conf
	cp /etc/resolv.conf "${bootstrap}"/etc/resolv.conf
	cp "${script_dir}"/settings.sh "${bootstrap}"/conty_settings.sh

	mkdir -p "${bootstrap}"/run/shm
}

unmount_chroot () {
	umount -l "${bootstrap}"
	for fs in proc sys dev/pts dev/shm dev; do
		umount "${bootstrap}"/"${fs}"
	done
}

run_in_chroot () {
	if [ -n "${CHROOT_AUR}" ]; then
		chroot --userspec=aur:aur "${bootstrap}" /usr/bin/env LANG=en_US.UTF-8 TERM=xterm PATH="/bin:/sbin:/usr/bin:/usr/sbin" "$@"
	else
		chroot "${bootstrap}" /usr/bin/env LANG=en_US.UTF-8 TERM=xterm PATH="/bin:/sbin:/usr/bin:/usr/sbin" "$@"
	fi
}

install_packages () {
	source /conty_settings.sh
	echo "Checking if packages are present in the repos, please wait..."

	declare -a bad_pkglist
	mapfile -t bad_pkglist < <(comm -23 \
									<(printf '%s\n' "${PACKAGES[@]}" | sort -u) \
									<(pacman -Slq | sort -u))
	if [ "${#bad_pkglist[@]}" -gt 0 ]; then
		echo "These packages are not available in arch repositories: " "${bad_pkglist[@]}"
		exit 1
	fi

	for i in {1..10}; do
		if pacman --noconfirm --needed -S "${PACKAGES[@]}" || [ "$?" -gt 127 ]; then
			break
		fi
	done

}

install_aur_packages () {
	cd /home/aur

	local good_aur_gpm_pkglist=""
	local gpm_aur_target="aur/lib32-gpm"

	export RUSTUP_HOME=/home/aur/.rustup
	export CARGO_HOME=/home/aur/.cargo
	mkdir -p "${CARGO_HOME}" || return 1
	wget --quiet --https-only \
		https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init \
		--output-document="${CARGO_HOME}/rustup-init" || return 1
	chmod 0755 "${CARGO_HOME}/rustup-init" || return 1
	if ! "${CARGO_HOME}/rustup-init" -y --no-modify-path --profile minimal \
		--target i686-unknown-linux-gnu; then
		rm -f "${CARGO_HOME}/rustup-init"
		return 1
	fi
	rm -f "${CARGO_HOME}/rustup-init"
	export RUSTUP_TOOLCHAIN=stable
	export PATH="${CARGO_HOME}/bin:${PATH}"

	echo "Checking if packages are present in the AUR, please wait..."
	for p in ${aur_pkgs}; do
		if ! paru --clonedir /home/aur -a -G "${p}" &>/dev/null; then
			bad_aur_pkglist="${bad_aur_pkglist} ${p}"
		elif [[ "${p}" == "${gpm_aur_target}" ]]; then
			good_aur_gpm_pkglist="${good_aur_gpm_pkglist} ${p}"
		else
			good_aur_pkglist="${good_aur_pkglist} ${p}"
		fi
	done

	if [[ -z "${good_aur_gpm_pkglist}" ]]; then
		echo "The AUR lib32-gpm package is required to build local lib32-aalib"
		return 1
	fi

	if [ -n "${bad_aur_pkglist}" ]; then
		echo ${bad_aur_pkglist} > /home/aur/bad_aur_pkglist.txt
	fi

	paru --noconfirm --sync --removemake --skipreview --useask --clonedir /home/aur --builddir /home/aur -a ${good_aur_gpm_pkglist} || return 1

	cd /home/aur/lib32-aalib || return 1
	makepkg --noconfirm --syncdeps --install || return 1
	cd /home/aur || return 1

	paru --noconfirm --sync --removemake --skipreview --useask --clonedir /home/aur --builddir /home/aur -a ${good_aur_pkglist} || return 1
}

build_wine_tkg () {
	local tkg_dir=/home/aur/wine-tkg
	local pkgdest=/home/aur/wine-packages

	git init "${tkg_dir}" || return 1
	git -C "${tkg_dir}" remote add origin https://github.com/Frogging-Family/wine-tkg-git.git || return 1
	git -C "${tkg_dir}" fetch --depth=1 origin d4866e76f4ad2057199c09e63548b84b65381a84 || return 1
	git -C "${tkg_dir}" checkout --detach FETCH_HEAD || return 1
	cd "${tkg_dir}"/wine-tkg-git || return 1
	cp /home/aur/.config/frogminer/wine-tkg-userpatches/*.my* wine-tkg-userpatches/ || return 1

	mkdir -p "${pkgdest}" || return 1
	PKGDEST="${pkgdest}" makepkg --noconfirm --syncdeps --rmdeps --install
}

build_local_openal () {
	cd /home/aur/lib32-openal || return 1
	makepkg --noconfirm --syncdeps --install
}

generate_pkg_licenses_file () {
	pacman -Qi | grep -E '^Name|Licenses' |  cut -d ":" -f 2 | paste -d ' ' - - > /pkglicenses.txt
}

generate_localegen () {
	printf '%s\n' "${LOCALES[@]}" > locale.gen
}

generate_mirrorlist () {
	printf '%s\n' "$MIRRORLIST" > mirrorlist
}

unset proxy
if [ -n "${DOWNLOAD_PROXY}" ]; then
	proxy=(-x "${DOWNLOAD_PROXY}")

	export http_proxy="${DOWNLOAD_PROXY}"
	export https_proxy="${DOWNLOAD_PROXY}"
	export HTTP_PROXY="${DOWNLOAD_PROXY}"
	export HTTPS_PROXY="${DOWNLOAD_PROXY}"
fi

cd "${script_dir}" || exit 1

if [ ! -f sha256sums.txt ] || [ ! -f archlinux-bootstrap-x86_64.tar.zst ]; then
	curl ${proxy[@]} -#LO "$BOOTSTRAP_SHA256SUM_FILE_URL" || (echo "Failed to download sha256sums.txt file"; exit 1)

	grep archlinux-bootstrap-x86_64.tar.zst sha256sums.txt > _
	mv -f _ sha256sums.txt

	for link in "${BOOTSTRAP_DOWNLOAD_URLS[@]}"; do
		echo "Downloading Arch Linux bootstrap from $link"
		curl ${proxy[@]} -#LO "$link"

		echo "Verifying the integrity of the bootstrap"
		if sha256sum -c sha256sums.txt &>/dev/null; then
			bootstrap_is_good=1
			break
		fi
		echo "Download failed, trying again with different mirror"
	done

	if [ -z "${bootstrap_is_good}" ]; then
		echo "Bootstrap download failed or its checksum is incorrect"
		rm -f archlinux-bootstrap-x86_64.tar.zst sha256sums.txt
		exit 1
	fi
fi

# Unmount first just in case
unmount_chroot

rm -rf "${bootstrap}"
zstd -dc archlinux-bootstrap-x86_64.tar.zst | tar -xf -

mount_chroot

generate_localegen

if command -v reflector 1>/dev/null; then
	echo "Generating mirrorlist..."
	reflector --connection-timeout 10 --download-timeout 10 --protocol https --score 10 --sort rate --save mirrorlist
	reflector_used=1
else
	generate_mirrorlist
fi

rm "${bootstrap}"/etc/locale.gen
mv locale.gen "${bootstrap}"/etc/locale.gen

if [ ! -f mirrorlist ]; then
	generate_mirrorlist
	reflector_used=0
fi

if [ -f mirrorlist ]; then
	rm "${bootstrap}"/etc/pacman.d/mirrorlist
	mv mirrorlist "${bootstrap}"/etc/pacman.d/mirrorlist
fi

#if [ -n "${DOWNLOAD_PROXY}" ]; then
#	sed "s,#XferCommand = /usr/bin/curl -L -C - -f -o %o %u,XferCommand = /usr/bin/curl ${proxy[0]} ${proxy[1]} -L -C - -f -o %o %u," "${bootstrap}"/etc/pacman.conf > _
#	mv -f _ "${bootstrap}"/etc/pacman.conf
#fi

sed 's/#DisableSandboxSyscalls/#DisableSandboxSyscalls\nDisableSandbox/' "${bootstrap}"/etc/pacman.conf > _
mv -f _ "${bootstrap}"/etc/pacman.conf

run_in_chroot pacman-key --init
run_in_chroot pacman-key --populate archlinux

# Add Chaotic-AUR repo
if ! run_in_chroot pacman-key --recv-key 3056513887B78AEB --keyserver keyserver.ubuntu.com; then
	chaotic_keyring_extract_dir="${bootstrap}/tmp/chaotic-keyring"
	mkdir -p "${chaotic_keyring_extract_dir}"
	curl -L --retry 3 -o "${chaotic_keyring_extract_dir}/chaotic-keyring.pkg.tar.zst" "https://cdn-mirror.chaotic.cx/chaotic-aur/chaotic-keyring.pkg.tar.zst"
	tar -xf "${chaotic_keyring_extract_dir}/chaotic-keyring.pkg.tar.zst" -C "${chaotic_keyring_extract_dir}"
	run_in_chroot pacman-key --add /tmp/chaotic-keyring/usr/share/pacman/keyrings/chaotic.gpg
	rm -rf "${chaotic_keyring_extract_dir}"
fi

run_in_chroot pacman-key --lsign-key 3056513887B78AEB

if ! run_in_chroot pacman --noconfirm -U \
	 'https://cdn-mirror.chaotic.cx/chaotic-aur/chaotic-keyring.pkg.tar.zst' \
	 'https://cdn-mirror.chaotic.cx/chaotic-aur/chaotic-mirrorlist.pkg.tar.zst'; then
	echo "Seems like Chaotic-AUR keyring or mirrorlist is currently unavailable"
	echo "Please try again later"
	exit 1
fi

{
	echo
	echo "[chaotic-aur]"
	echo "Include = /etc/pacman.d/chaotic-mirrorlist"
} >> "${bootstrap}"/etc/pacman.conf

# Enable multilib for the 32-bit Wine TKG build.
sed -i '/^#\[multilib\]$/,/^#Include = \/etc\/pacman.d\/mirrorlist$/ s/^#//' "${bootstrap}"/etc/pacman.conf
if ! grep -qE '^\[multilib\]$' "${bootstrap}"/etc/pacman.conf; then
	{
		echo
		echo "[multilib]"
		echo "Include = /etc/pacman.d/mirrorlist"
	} >> "${bootstrap}"/etc/pacman.conf
fi

# Do not install unneeded files (man pages and Nvidia firmwares)
sed 's/#NoExtract   =/NoExtract   = usr\/lib\/firmware\/nvidia\/\* usr\/share\/man\/\*/' "${bootstrap}"/etc/pacman.conf > _
mv -f _ "${bootstrap}"/etc/pacman.conf

run_in_chroot pacman -Sy archlinux-keyring --noconfirm
run_in_chroot pacman -Su --noconfirm

if [ -n "$ENABLE_ALHP_REPO" ]; then
	run_in_chroot pacman --noconfirm --needed -S alhp-keyring alhp-mirrorlist
	sed "s/\[core\]/\[core-x86-64-v${ALHP_FEATURE_LEVEL}\]\nInclude = \/etc\/pacman.d\/alhp-mirrorlist\n\n\[extra-x86-64-v${ALHP_FEATURE_LEVEL}\]\nInclude = \/etc\/pacman.d\/alhp-mirrorlist\n\n\[core\]/" "${bootstrap}"/etc/pacman.conf > _
	mv -f _ "${bootstrap}"/etc/pacman.conf
	run_in_chroot pacman -Syu --noconfirm
fi

date -u +"%d-%m-%Y %H:%M (DMY UTC)" > "${bootstrap}"/version

# These packages are required for the self-update feature to work properly
run_in_chroot pacman --noconfirm --needed -S base reflector squashfs-tools fakeroot

# Regenerate the mirrorlist with reflector if reflector was not used before
if [ -z "${reflector_used}" ]; then
	echo "Generating mirrorlist..."
	run_in_chroot reflector --connection-timeout 10 --download-timeout 10 --protocol https --score 10 --sort rate --save /etc/pacman.d/mirrorlist
 	run_in_chroot pacman -Syu --noconfirm
fi

export -f install_packages
if ! run_in_chroot bash -c install_packages; then
	unmount_chroot
	exit 1
fi

if [ "${#AUR_PACKAGES[@]}" -ne 0 ]; then
	run_in_chroot pacman --noconfirm --needed -S base-devel paru
	run_in_chroot useradd -m -G wheel aur
	echo "%wheel ALL=(ALL:ALL) NOPASSWD: ALL" >> "${bootstrap}"/etc/sudoers

	mkdir -p "${bootstrap}"/home/aur/.config/frogminer
	mkdir -p "${bootstrap}"/home/aur/.config/frogminer/wine-tkg-userpatches
	mkdir -p "${bootstrap}"/home/aur/lib32-openal
	mkdir -p "${bootstrap}"/home/aur/lib32-aalib
	if ! cp "${script_dir}"/wine-tkg.cfg "${bootstrap}"/home/aur/.config/frogminer/wine-tkg.cfg ||
		! cp "${script_dir}"/wine-tkg-userpatches/*.my* "${bootstrap}"/home/aur/.config/frogminer/wine-tkg-userpatches/ ||
		! cp "${script_dir}"/wine-tkg-deps/lib32-aalib/PKGBUILD "${bootstrap}"/home/aur/lib32-aalib/ ||
		! cp "${script_dir}"/wine-tkg-deps/lib32-aalib/aclocal-fixes.patch "${bootstrap}"/home/aur/lib32-aalib/ ||
		! cp "${script_dir}"/wine-tkg-deps/lib32-aalib/aalinuxkbd-gcc-fixes.patch "${bootstrap}"/home/aur/lib32-aalib/ ||
		! cp "${script_dir}"/wine-tkg-deps/lib32-aalib/aaxkbd-xutil.patch "${bootstrap}"/home/aur/lib32-aalib/ ||
		! cp "${script_dir}"/wine-tkg-deps/lib32-aalib/aacurses-getmax.patch "${bootstrap}"/home/aur/lib32-aalib/ ||
		! cp "${script_dir}"/wine-tkg-deps/lib32-aalib/aalib-stdlib.patch "${bootstrap}"/home/aur/lib32-aalib/ ||
		! cp "${script_dir}"/wine-tkg-deps/lib32-aalib/aaregist-string.patch "${bootstrap}"/home/aur/lib32-aalib/ ||
		! cp "${script_dir}"/wine-tkg-deps/lib32-openal/PKGBUILD "${bootstrap}"/home/aur/lib32-openal/ ||
		! run_in_chroot chown -R aur:aur /home/aur/.config/frogminer; then
		echo "Failed to configure Wine TKG build"
		unmount_chroot
		exit 1
	fi
	if ! run_in_chroot chown -R aur:aur /home/aur/lib32-openal; then
		echo "Failed to configure local 32-bit multimedia dependencies"
		unmount_chroot
		exit 1
	fi
	if ! run_in_chroot chown -R aur:aur /home/aur/lib32-aalib; then
		echo "Failed to configure local 32-bit AALib"
		unmount_chroot
		exit 1
	fi

	export -f build_local_openal
	if ! CHROOT_AUR=1 HOME=/home/aur run_in_chroot bash -c build_local_openal; then
		echo "Failed to build local 32-bit OpenAL"
		unmount_chroot
		exit 1
	fi

	for p in "${AUR_PACKAGES[@]}"; do
		aur_pkgs="${aur_pkgs} aur/${p}"
	done
	export aur_pkgs

	export -f install_aur_packages
	if ! CHROOT_AUR=1 HOME=/home/aur run_in_chroot bash -c install_aur_packages; then
		echo "Failed to install AUR dependencies"
		unmount_chroot
		exit 1
	fi

	required_wine32_deps=(
		lib32-aalib lib32-openal lib32-gstreamer
		lib32-gst-plugins-base-libs lib32-gst-plugins-good
	)
	missing_wine32_deps=()
	for p in "${required_wine32_deps[@]}"; do
		if ! run_in_chroot pacman -T "${p}" >/dev/null 2>&1; then
			missing_wine32_deps+=("${p}")
		fi
	done
	if [ "${#missing_wine32_deps[@]}" -gt 0 ]; then
		echo "Required Arch multilib Wine dependencies are missing: ${missing_wine32_deps[*]}"
		unmount_chroot
		exit 1
	fi

	export -f build_wine_tkg
	if ! CHROOT_AUR=1 HOME=/home/aur run_in_chroot bash -c build_wine_tkg; then
		echo "Wine TKG build or installation failed"
		unmount_chroot
		exit 1
	fi

	wine_package_dir="${script_dir}/wine-packages"
	mapfile -t wine_packages < <(find "${bootstrap}"/home/aur/wine-packages -maxdepth 1 -type f -name '*.pkg.tar.zst' -print)
	if [ "${#wine_packages[@]}" -ne 1 ]; then
		echo "Expected one installable Wine Arch package, found ${#wine_packages[@]}"
		unmount_chroot
		exit 1
	fi
	if ! mkdir -p "${wine_package_dir}"; then
		echo "Failed to create the Wine package export directory"
		unmount_chroot
		exit 1
	fi
	if ! cp -f "${wine_packages[0]}" "${wine_package_dir}/"; then
		echo "Failed to export the installable Wine Arch package"
		unmount_chroot
		exit 1
	fi

	if [ -f "${bootstrap}"/home/aur/bad_aur_pkglist.txt ]; then
		mv "${bootstrap}"/home/aur/bad_aur_pkglist.txt "${bootstrap}"/opt
	fi
	rm -rf "${bootstrap}"/home/aur
fi

if ! run_in_chroot wine --version; then
	echo "Wine TKG did not install or could not start"
	unmount_chroot
	exit 1
fi

run_in_chroot pacman -Rdd --noconfirm linux mkinitcpio mkinitcpio-busybox

run_in_chroot locale-gen

echo "Generating package info, please wait..."

# Generate a list of installed packages
run_in_chroot pacman -Q > "${bootstrap}"/pkglist.x86_64.txt

if ! grep -qE '^lib32-' "${bootstrap}"/pkglist.x86_64.txt; then
	echo "Wmultilib build contains no installed lib32 packages"
	unmount_chroot
	exit 1
fi

if ! grep -qE '^[[:space:]]*\[multilib(-x86-64-v[0-9]+)?\]' "${bootstrap}"/etc/pacman.conf; then
	echo "Wmultilib build has no active multilib repository"
	unmount_chroot
	exit 1
fi

# Generate a list of licenses of installed packages
export -f generate_pkg_licenses_file
run_in_chroot bash -c generate_pkg_licenses_file

sed 's/DownloadUser = alpm/#DownloadUser = alpm/' "${bootstrap}"/etc/pacman.conf > _
mv -f _ "${bootstrap}"/etc/pacman.conf


unmount_chroot

# Clear pacman package cache
rm -f "${bootstrap}"/var/cache/pacman/pkg/*

# Create some empty files and directories
# This is needed for bubblewrap to be able to bind real files/dirs to them
# later in the conty-start.sh script
mkdir "${bootstrap}"/media
mkdir "${bootstrap}"/initrd
mkdir -p "${bootstrap}"/usr/share/steam/compatibilitytools.d
touch "${bootstrap}"/etc/asound.conf
touch "${bootstrap}"/etc/localtime
chmod 755 "${bootstrap}"/root

# Enable full font hinting
rm -f "${bootstrap}"/etc/fonts/conf.d/10-hinting-slight.conf
ln -s /usr/share/fontconfig/conf.avail/10-hinting-full.conf "${bootstrap}"/etc/fonts/conf.d

# --- Inicio: Instalación de winetricks (sin dependencia de wine) ---
echo "Downloading winetricks from upstream..."
curl -L --retry 3 -f -o "${bootstrap}"/usr/bin/winetricks \
    https://raw.githubusercontent.com/Winetricks/winetricks/master/src/winetricks
chmod +x "${bootstrap}"/usr/bin/winetricks

# Verificación opcional: que el script sea válido y tenga tamaño razonable
if [ ! -s "${bootstrap}"/usr/bin/winetricks ] || ! head -1 "${bootstrap}"/usr/bin/winetricks | grep -q '^#!/'; then
    echo "ERROR: winetricks download failed or file is corrupt"
    exit 1
fi
echo "winetricks installed at /usr/bin/winetricks"
# --- Fin: Instalación de winetricks ---

# --- Start: Heronite installation (always latest version) ---
echo "Fetching latest Heronite release info from GitHub API..."

HERONITE_TAG=$(curl -sL --retry 3 https://api.github.com/repos/RafaelGoulartB/Heronite/releases/latest \
    | jq -r '.tag_name')

if [ -z "$HERONITE_TAG" ] || [ "$HERONITE_TAG" = "null" ]; then
    echo "ERROR: Could not determine the latest Heronite version from GitHub."
    exit 1
fi

HERONITE_VERSION="${HERONITE_TAG#v}"
HERONITE_PKG="heronite-${HERONITE_VERSION}-1-x86_64.pkg.tar.zst"
HERONITE_URL="https://github.com/RafaelGoulartB/Heronite/releases/download/${HERONITE_TAG}/${HERONITE_PKG}"
HERONITE_TMP="${bootstrap}/tmp/${HERONITE_PKG}"

echo "Latest version detected: ${HERONITE_VERSION}"
echo "Downloading Heronite ${HERONITE_VERSION} from GitHub releases..."

curl -L --retry 3 -f -o "${HERONITE_TMP}" "${HERONITE_URL}"

if [ ! -s "${HERONITE_TMP}" ] || ! file "${HERONITE_TMP}" | grep -q 'Zstandard'; then
    echo "ERROR: Heronite download failed or file is corrupt"
    exit 1
fi

# --- BEGIN: Make bootstrap a mountpoint so pacman can determine root ---
echo "Making ${bootstrap} a mountpoint for pacman..."
mount --bind "${bootstrap}" "${bootstrap}"
# --- END: Make bootstrap a mountpoint ---

# --- BEGIN: Mount virtual filesystems for pacman ---
echo "Mounting virtual filesystems for chroot..."
mount -t proc /proc "${bootstrap}/proc"
mount --rbind /sys "${bootstrap}/sys"
mount --rbind /dev "${bootstrap}/dev"
mount --rbind /run "${bootstrap}/run"
# Ensure /etc/mtab exists (symlink to /proc/self/mounts is standard)
if [ ! -e "${bootstrap}/etc/mtab" ]; then
    ln -sf /proc/self/mounts "${bootstrap}/etc/mtab"
fi
# --- END: Mount virtual filesystems ---

echo "Installing Heronite package into the bootstrap..."
chroot "${bootstrap}" pacman -U --noconfirm "/tmp/${HERONITE_PKG}"

# --- BEGIN: Cleanup mounts ---
echo "Unmounting virtual filesystems..."
umount -R "${bootstrap}/run"  || true
umount -R "${bootstrap}/dev"  || true
umount -R "${bootstrap}/sys"  || true
umount -R "${bootstrap}/proc" || true
umount    "${bootstrap}"      || true   # <-- Desmonta el bind mount raíz
# --- END: Cleanup mounts ---

rm -f "${HERONITE_TMP}"

echo "Heronite ${HERONITE_VERSION} installed successfully (binary: /usr/bin/heronite-rs)"
# --- End: Heronite installation ---

clear
echo "Done"

if [ -f "${bootstrap}"/opt/bad_aur_pkglist.txt ]; then
	echo
	echo "These packages are either not in the AUR or yay failed to download their"
	echo "PKGBUILDs:"
	cat "${bootstrap}"/opt/bad_aur_pkglist.txt
	rm "${bootstrap}"/opt/bad_aur_pkglist.txt
fi
