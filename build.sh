#!/usr/bin/env bash
set -euo pipefail

OS_NAME="ICS MinterOS"
OS_VERSION="3.10.55.96"
OS_EDITION="Demo Unit Edition (DUE)"
OS_CODENAME="bookworm"
ARCH="${1:-amd64}"

WORK_DIR="$(pwd)/work-${ARCH}"
ROOTFS_DIR="${WORK_DIR}/chroot"
ISO_DIR="${WORK_DIR}/iso"
OUT_DIR="$(pwd)/out"

ICS_OFFICE_DEB_URL="${ICS_OFFICE_DEB_URL:-}"
ICS_BROWSER_DEB_URL="${ICS_BROWSER_DEB_URL:-}"
ZENMESSANGER_DEB_URL="${ZENMESSANGER_DEB_URL:-}"

case "$ARCH" in
  amd64)
    KERNEL_PKG="linux-image-amd64"
    GRUB_EFI_PKG="grub-efi-amd64-bin"
    ;;
  i386)
    KERNEL_PKG="linux-image-686-pae"
    GRUB_EFI_PKG="grub-efi-ia32-bin"
    ;;
  *)
    echo "Architecture non supportee: $ARCH (utiliser amd64 ou i386)"
    exit 1
    ;;
esac

echo "[ICS MinterOS] Preparation du build (${OS_NAME} ${OS_VERSION} ${OS_EDITION} - ${ARCH})"
rm -rf "$WORK_DIR"
mkdir -p "$ROOTFS_DIR" "$ISO_DIR/live" "$ISO_DIR/boot/grub" "$OUT_DIR"

# 1. Bootstrap Debian minimal
debootstrap --arch="$ARCH" --variant=minbase "$OS_CODENAME" "$ROOTFS_DIR" http://deb.debian.org/debian

# 2. Sources APT (main, contrib, non-free, non-free-firmware)
cat > "${ROOTFS_DIR}/etc/apt/sources.list" <<EOF
deb http://deb.debian.org/debian ${OS_CODENAME} main contrib non-free non-free-firmware
deb http://deb.debian.org/debian-security ${OS_CODENAME}-security main contrib non-free non-free-firmware
deb http://deb.debian.org/debian ${OS_CODENAME}-updates main contrib non-free non-free-firmware
EOF

# 3. Identite OS
cat > "${ROOTFS_DIR}/etc/os-release" <<EOF
PRETTY_NAME="${OS_NAME} ${OS_VERSION} ${OS_EDITION}"
NAME="${OS_NAME}"
VERSION_ID="${OS_VERSION}"
VERSION="${OS_VERSION} ${OS_EDITION}"
ID=ics-minteros
ID_LIKE=debian
HOME_URL="https://github.com/"
EOF

cat > "${ROOTFS_DIR}/etc/issue" <<EOF
${OS_NAME} ${OS_VERSION} ${OS_EDITION} (\l)
EOF

# 4. Script de detection automatique des drivers au premier demarrage
mkdir -p "${ROOTFS_DIR}/usr/local/bin" "${ROOTFS_DIR}/var/lib/ics-minteros"
cat > "${ROOTFS_DIR}/usr/local/bin/ics-firstboot-drivers.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

STATE_FILE="/var/lib/ics-minteros/firstboot-drivers.done"
LOG_FILE="/var/log/ics-firstboot-drivers.log"

if [ -f "$STATE_FILE" ]; then
  exit 0
fi

echo "[ICS Driver Auto-Detect] Demarrage - $(date)" | tee -a "$LOG_FILE"
apt-get update -qq || true

# Firmware et detection PCI/USB
apt-get install -y --no-install-recommends pciutils usbutils firmware-linux-free || true

if apt-cache show firmware-linux-nonfree >/dev/null 2>&1; then
  apt-get install -y --no-install-recommends firmware-linux-nonfree || true
fi

# Detection GPU / Wi-Fi / Audio
VGA_INFO="$(lspci -nn | grep -iE 'vga|3d|display' || true)"
NET_INFO="$(lspci -nn | grep -iE 'network|ethernet|wireless' || true)"
echo "GPU: $VGA_INFO" >> "$LOG_FILE"
echo "NET: $NET_INFO" >> "$LOG_FILE"

if echo "$VGA_INFO" | grep -qi 'nvidia'; then
  apt-get install -y --no-install-recommends nvidia-detect || true
elif echo "$VGA_INFO" | grep -qiE 'amd|ati|radeon'; then
  apt-get install -y --no-install-recommends firmware-amd-graphics xserver-xorg-video-amdgpu || true
elif echo "$VGA_INFO" | grep -qi 'intel'; then
  apt-get install -y --no-install-recommends firmware-misc-nonfree xserver-xorg-video-intel || true
fi

if echo "$NET_INFO" | grep -qiE 'realtek|atheros|broadcom|iwlwifi'; then
  apt-get install -y --no-install-recommends firmware-iwlwifi firmware-realtek || true
fi

modprobe -a snd_hda_intel uvcvideo 2>/dev/null || true

touch "$STATE_FILE"
echo "[ICS Driver Auto-Detect] Termine." | tee -a "$LOG_FILE"
EOF
chmod +x "${ROOTFS_DIR}/usr/local/bin/ics-firstboot-drivers.sh"

cat > "${ROOTFS_DIR}/etc/systemd/system/ics-firstboot-drivers.service" <<'EOF'
[Unit]
Description=ICS MinterOS First-Boot Automatic Driver Detection
After=network-online.target local-fs.target
ConditionPathExists=!/var/lib/ics-minteros/firstboot-drivers.done

[Service]
Type=oneshot
ExecStart=/usr/local/bin/ics-firstboot-drivers.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

# 5. Installateur personnalise : ICS Installer Service
cat > "${ROOTFS_DIR}/usr/local/bin/ics-installer-service" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

clear
echo "=========================================================="
echo "  ICS Installer Service - ICS MinterOS 3.10.55.96 (DUE)"
echo "=========================================================="
echo "1) Installer ICS MinterOS sur un disque cible"
echo "2) Verifier les peripheriques et pilotes detectes"
echo "3) Quitter"
read -rp "Choix [1-3]: " CHOICE

case "$CHOICE" in
  1)
    lsblk -d -o NAME,SIZE,MODEL,TRAN
    read -rp "Disque cible (ex: /dev/sda ou /dev/nvme0n1): " TARGET
    if [ ! -b "$TARGET" ]; then
      echo "Peripherique invalide: $TARGET"
      exit 1
    fi
    read -rp "ATTENTION: toutes les donnees sur $TARGET seront effacees. Taper YES: " CONFIRM
    [ "$CONFIRM" = "YES" ] || exit 1

    parted -s "$TARGET" mklabel gpt
    parted -s "$TARGET" mkpart primary ext4 1MiB 100%
    PART="${TARGET}1"
    [[ "$TARGET" == *"nvme"* ]] && PART="${TARGET}p1"

    mkfs.ext4 -F -L "ICS_MINTER_DUE" "$PART"
    mkdir -p /mnt/ics-target
    mount "$PART" /mnt/ics-target
    rsync -aHAX --exclude=/proc --exclude=/sys --exclude=/dev --exclude=/run --exclude=/mnt / /mnt/ics-target/
    mkdir -p /mnt/ics-target/{proc,sys,dev,run,mnt}
    rm -f /mnt/ics-target/var/lib/ics-minteros/firstboot-drivers.done

    grub-install --target=i386-pc --boot-directory=/mnt/ics-target/boot "$TARGET" || true
    grub-mkconfig -o /mnt/ics-target/boot/grub/grub.cfg || true
    echo "Installation terminee. Redemarrez le systeme."
    ;;
  2)
    lspci -nnk | head -n 40
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "${ROOTFS_DIR}/usr/local/bin/ics-installer-service"

cat > "${ROOTFS_DIR}/etc/systemd/system/ics-installer-service.service" <<'EOF'
[Unit]
Description=ICS Installer Service (Demo Unit Edition)
After=multi-user.target

[Service]
Type=simple
StandardInput=tty
TTYPath=/dev/tty2
ExecStart=/usr/local/bin/ics-installer-service
Restart=no

[Install]
WantedBy=multi-user.target
EOF

# 6. Applications : ICS Office, ICS Browser, ZENMessanger
install_app_pkg() {
  local name="$1"
  local url="$2"
  local bin_name="$3"
  local desc="$4"

  if [ -n "$url" ]; then
    echo "Telechargement de ${name}..."
    curl -fsSL "$url" -o "${ROOTFS_DIR}/tmp/${bin_name}.deb"
    chroot "$ROOTFS_DIR" dpkg -i "/tmp/${bin_name}.deb" || chroot "$ROOTFS_DIR" apt-get -f install -y
    rm -f "${ROOTFS_DIR}/tmp/${bin_name}.deb"
  else
    cat > "${ROOTFS_DIR}/usr/local/bin/${bin_name}" <<EOF
#!/usr/bin/env bash
echo "${name} - ${desc} (ICS MinterOS DUE)"
EOF
    chmod +x "${ROOTFS_DIR}/usr/local/bin/${bin_name}"
  fi

  mkdir -p "${ROOTFS_DIR}/usr/share/applications"
  cat > "${ROOTFS_DIR}/usr/share/applications/${bin_name}.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=${name}
Comment=${desc}
Exec=/usr/local/bin/${bin_name}
Terminal=false
Categories=Utility;
EOF
}

install_app_pkg "ICS Office" "$ICS_OFFICE_DEB_URL" "ics-office" "Suite bureautique ICS"
install_app_pkg "ICS Browser" "$ICS_BROWSER_DEB_URL" "ics-browser" "Navigateur web ICS"
install_app_pkg "ZENMessanger" "$ZENMESSANGER_DEB_URL" "zenmessanger" "Messagerie ZENMessanger"

# 7. Paquets systeme Live & chroot
mount --bind /dev "${ROOTFS_DIR}/dev"
mount --bind /proc "${ROOTFS_DIR}/proc"
mount --bind /sys "${ROOTFS_DIR}/sys"
trap 'umount -lf "${ROOTFS_DIR}/dev" "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys" 2>/dev/null || true' EXIT

chroot "$ROOTFS_DIR" env DEBIAN_FRONTEND=noninteractive apt-get update
chroot "$ROOTFS_DIR" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  "$KERNEL_PKG" \
  live-boot \
  systemd-sysv \
  network-manager \
  sudo \
  curl \
  ca-certificates \
  rsync \
  parted \
  grub-pc-bin \
  "$GRUB_EFI_PKG" \
  xserver-xorg-core \
  xfce4 \
  lightdm

chroot "$ROOTFS_DIR" systemctl enable ics-firstboot-drivers.service
chroot "$ROOTFS_DIR" systemctl enable ics-installer-service.service

# Utilisateur Demo Unit
chroot "$ROOTFS_DIR" id -u demo >/dev/null 2>&1 || chroot "$ROOTFS_DIR" useradd -m -s /bin/bash -G sudo demo
echo "demo:demo" | chroot "$ROOTFS_DIR" chpasswd
chroot "$ROOTFS_DIR" apt-get clean

umount -lf "${ROOTFS_DIR}/dev" "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys"
trap - EXIT

# 8. Noyau et initrd pour l'ISO Live
KERNEL_IMG="$(find "${ROOTFS_DIR}/boot" -maxdepth 1 -name 'vmlinuz-*' | sort -V | tail -n 1)"
INITRD_IMG="$(find "${ROOTFS_DIR}/boot" -maxdepth 1 -name 'initrd.img-*' | sort -V | tail -n 1)"
cp "$KERNEL_IMG" "${ISO_DIR}/live/vmlinuz"
cp "$INITRD_IMG" "${ISO_DIR}/live/initrd.img"

# 9. SquashFS
mksquashfs "$ROOTFS_DIR" "${ISO_DIR}/live/filesystem.squashfs" -comp xz -e boot

# 10. Configuration GRUB ISO
cat > "${ISO_DIR}/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=5

menuentry "${OS_NAME} ${OS_VERSION} ${OS_EDITION} (${ARCH})" {
  linux /live/vmlinuz boot=live components quiet splash
  initrd /live/initrd.img
}

menuentry "${OS_NAME} - Lancer ICS Installer Service (TTY2)" {
  linux /live/vmlinuz boot=live components systemd.unit=ics-installer-service.service
  initrd /live/initrd.img
}
EOF

# 11. Generation ISO hybride
ISO_NAME="ICS-MinterOS-${OS_VERSION}-DUE-${ARCH}.iso"
grub-mkrescue -o "${OUT_DIR}/${ISO_NAME}" "$ISO_DIR"
sha256sum "${OUT_DIR}/${ISO_NAME}" > "${OUT_DIR}/${ISO_NAME}.sha256"

echo "[ICS MinterOS] ISO generee: ${OUT_DIR}/${ISO_NAME}"
