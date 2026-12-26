#!/usr/bin/env bash
set -euo pipefail

OS_NAME="ICS MinterOS"
OS_VERSION="3.10.55.96"
OS_EDITION="ARM"
OS_CODENAME="chocolatier"
DEBIAN_SUITE="bookworm"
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

echo "[ICS MinterOS] Build ${OS_NAME} ${OS_VERSION} ${OS_EDITION} (${OS_CODENAME}) - ${ARCH}"
rm -rf "$WORK_DIR"
mkdir -p "$ROOTFS_DIR" "$ISO_DIR/live" "$ISO_DIR/boot/grub" "$OUT_DIR"

# 1. Bootstrap Debian minimal
debootstrap --arch="$ARCH" --variant=minbase "$DEBIAN_SUITE" "$ROOTFS_DIR" http://deb.debian.org/debian

# 2. Sources APT (avec backports pour augmenter les chances de trouver des drivers recents)
cat > "${ROOTFS_DIR}/etc/apt/sources.list" <<EOF
deb http://deb.debian.org/debian ${DEBIAN_SUITE} main contrib non-free non-free-firmware
deb http://deb.debian.org/debian-security ${DEBIAN_SUITE}-security main contrib non-free non-free-firmware
deb http://deb.debian.org/debian ${DEBIAN_SUITE}-updates main contrib non-free non-free-firmware
deb http://deb.debian.org/debian ${DEBIAN_SUITE}-backports main contrib non-free non-free-firmware
EOF

# 3. Identite OS
cat > "${ROOTFS_DIR}/etc/os-release" <<EOF
PRETTY_NAME="${OS_NAME} ${OS_VERSION} ${OS_EDITION} (${OS_CODENAME})"
NAME="${OS_NAME}"
VERSION_ID="${OS_VERSION}"
VERSION="${OS_VERSION} ${OS_EDITION}"
VERSION_CODENAME="${OS_CODENAME}"
ID=ics-minteros
ID_LIKE=debian
HOME_URL="https://github.com/"
EOF

cat > "${ROOTFS_DIR}/etc/issue" <<EOF
${OS_NAME} ${OS_VERSION} ${OS_EDITION} [${OS_CODENAME}] (\l)
EOF

# 4. Recherche automatique de drivers si absents (boot + fallback APT/modalias)
mkdir -p "${ROOTFS_DIR}/usr/local/bin" "${ROOTFS_DIR}/var/lib/ics-minteros"
cat > "${ROOTFS_DIR}/usr/local/bin/ics-auto-driver-search.sh" <<'EOF'
#!/usr/bin/env bash
set -u

LOG="/var/log/ics-driver-search.log"
mkdir -p /var/log /var/lib/ics-minteros

log() {
  echo "[$(date '+%F %T')] $*" | tee -a "$LOG"
}

log "Debut recherche automatique de drivers..."
apt-get update -qq >/dev/null 2>&1 || true

# 1) Installer les firmwares de base si absents
for pkg in firmware-linux-free firmware-linux-nonfree firmware-misc-nonfree firmware-iwlwifi firmware-realtek firmware-amd-graphics; do
  if ! dpkg -s "$pkg" >/dev/null 2>&1 && apt-cache show "$pkg" >/dev/null 2>&1; then
    log "Installation firmware manquant: $pkg"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$pkg" >>"$LOG" 2>&1 || true
  fi
done

# 2) Scanner les modalias PCI / USB sans driver charge
MODALIAS_LIST=()
while IFS= read -r -d '' alias_val; do
  MODALIAS_LIST+=("$alias_val")
done < <(find /sys/devices -name modalias -print0 2>/dev/null | xargs -0 -r cat 2>/dev/null | tr '\n' '\0' || true)

# Tenter de charger les modules correspondants
if command -v modprobe >/dev/null 2>&1; then
  for dev_path in /sys/bus/pci/devices/* /sys/bus/usb/devices/*; do
    [ -e "$dev_path/modalias" ] || continue
    if [ ! -e "$dev_path/driver" ]; then
      alias_str="$(cat "$dev_path/modalias" 2>/dev/null || true)"
      [ -n "$alias_str" ] || continue
      mod_name="$(modprobe --resolve-alias "$alias_str" 2>/dev/null | head -n 1 || true)"
      if [ -n "$mod_name" ]; then
        log "Chargement module detecte: $mod_name"
        modprobe "$mod_name" >>"$LOG" 2>&1 || true
      else
        log "Driver absent pour modalias: $alias_str -> recherche APT..."
        # Recherche de paquets dkms / firmware / modules lies
        CANDIDATES="$(apt-cache search --names-only 'firmware-|dkms|nvidia|amdgpu|rtl|iwl|broadcom|input|hid' 2>/dev/null | awk '{print $1}' | head -n 10 || true)"
        for cand in $CANDIDATES; do
          if echo "$alias_str" | grep -qiE '8086|14e4|10ec|10de|1002'; then
            if apt-cache show "$cand" >/dev/null 2>&1 && ! dpkg -s "$cand" >/dev/null 2>&1; then
              DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$cand" >>"$LOG" 2>&1 || true
              break
            fi
          fi
        done
      fi
    fi
  done
fi

# 3) Fallback backports si des peripheriques restent sans pilote
if grep -q "Driver absent" "$LOG" 2>/dev/null; then
  SUITE="$(awk -F= '/^VERSION_CODENAME=/{print $2}' /etc/os-release 2>/dev/null || echo bookworm)"
  log "Recherche complementaire dans backports / modules noyau..."
  DEBIAN_FRONTEND=noninteractive apt-get -t "${SUITE}-backports" install -y --no-install-recommends firmware-linux >>"$LOG" 2>&1 || true
fi

# 4) Rechargement udev
udevadm trigger --action=add >>"$LOG" 2>&1 || true
udevadm settle >>"$LOG" 2>&1 || true
log "Recherche automatique terminee."
EOF
chmod +x "${ROOTFS_DIR}/usr/local/bin/ics-auto-driver-search.sh"

cat > "${ROOTFS_DIR}/etc/systemd/system/ics-auto-driver-search.service" <<'EOF'
[Unit]
Description=ICS MinterOS Automatic Driver Search & Fallback
After=network-online.target systemd-udevd.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/ics-auto-driver-search.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

# 5. ICS Installer Service
cat > "${ROOTFS_DIR}/usr/local/bin/ics-installer-service" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

clear
echo "=========================================================="
echo "  ICS Installer Service - ICS MinterOS 3.10.55.96 ARM"
echo "  Codename: chocolatier (No Password Mode)"
echo "=========================================================="
echo "1) Installer sur un disque cible"
echo "2) Lancer recherche automatique de drivers"
echo "3) Quitter"
read -rp "Choix [1-3]: " CHOICE

case "$CHOICE" in
  1)
    lsblk -d -o NAME,SIZE,MODEL,TRAN
    read -rp "Disque cible (ex: /dev/sda ou /dev/nvme0n1): " TARGET
    [ -b "$TARGET" ] || exit 1
    parted -s "$TARGET" mklabel gpt
    parted -s "$TARGET" mkpart primary ext4 1MiB 100%
    PART="${TARGET}1"
    [[ "$TARGET" == *"nvme"* ]] && PART="${TARGET}p1"
    mkfs.ext4 -F -L "ICS_MINTER_ARM" "$PART"
    mkdir -p /mnt/ics-target
    mount "$PART" /mnt/ics-target
    rsync -aHAX --exclude=/proc --exclude=/sys --exclude=/dev --exclude=/run --exclude=/mnt / /mnt/ics-target/
    mkdir -p /mnt/ics-target/{proc,sys,dev,run,mnt}
    grub-install --target=i386-pc --boot-directory=/mnt/ics-target/boot "$TARGET" || true
    grub-mkconfig -o /mnt/ics-target/boot/grub/grub.cfg || true
    echo "Installation terminee."
    ;;
  2)
    /usr/local/bin/ics-auto-driver-search.sh
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "${ROOTFS_DIR}/usr/local/bin/ics-installer-service"

cat > "${ROOTFS_DIR}/etc/systemd/system/ics-installer-service.service" <<'EOF'
[Unit]
Description=ICS Installer Service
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
    curl -fsSL "$url" -o "${ROOTFS_DIR}/tmp/${bin_name}.deb"
    chroot "$ROOTFS_DIR" dpkg -i "/tmp/${bin_name}.deb" || chroot "$ROOTFS_DIR" apt-get -f install -y
    rm -f "${ROOTFS_DIR}/tmp/${bin_name}.deb"
  else
    cat > "${ROOTFS_DIR}/usr/local/bin/${bin_name}" <<EOF
#!/usr/bin/env bash
echo "${name} - ${desc} (ICS MinterOS ARM - chocolatier)"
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

# 7. Chroot : paquets + configuration SANS MOT DE PASSE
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
  pciutils \
  usbutils \
  grub-pc-bin \
  "$GRUB_EFI_PKG" \
  phosh-core \
  phoc \
  squeekboard \
  lightdm \
  lightdm-gtk-greeter

# Utilisateur demo sans mot de passe + sudo NOPASSWD
chroot "$ROOTFS_DIR" id -u demo >/dev/null 2>&1 || chroot "$ROOTFS_DIR" useradd -m -s /bin/bash -G sudo demo
chroot "$ROOTFS_DIR" passwd -d demo
chroot "$ROOTFS_DIR" passwd -d root
echo "demo ALL=(ALL) NOPASSWD: ALL" > "${ROOTFS_DIR}/etc/sudoers.d/90-ics-nopasswd"
chmod 0440 "${ROOTFS_DIR}/etc/sudoers.d/90-ics-nopasswd"

# Autologin TTY1 sans mot de passe
mkdir -p "${ROOTFS_DIR}/etc/systemd/system/getty@tty1.service.d"
cat > "${ROOTFS_DIR}/etc/systemd/system/getty@tty1.service.d/autologin.conf" <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin demo --noclear %I \$TERM
EOF

# Autologin LightDM (interface mobile Phosh)
mkdir -p "${ROOTFS_DIR}/etc/lightdm/lightdm.conf.d"
cat > "${ROOTFS_DIR}/etc/lightdm/lightdm.conf.d/50-ics-mobile.conf" <<EOF
[Seat:*]
user-session=phosh
autologin-user=demo
autologin-user-timeout=0
EOF

chroot "$ROOTFS_DIR" systemctl enable ics-auto-driver-search.service
chroot "$ROOTFS_DIR" systemctl enable ics-installer-service.service
chroot "$ROOTFS_DIR" apt-get clean

umount -lf "${ROOTFS_DIR}/dev" "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys"
trap - EXIT

# 8. Noyau, initrd, SquashFS & ISO
KERNEL_IMG="$(find "${ROOTFS_DIR}/boot" -maxdepth 1 -name 'vmlinuz-*' | sort -V | tail -n 1)"
INITRD_IMG="$(find "${ROOTFS_DIR}/boot" -maxdepth 1 -name 'initrd.img-*' | sort -V | tail -n 1)"
cp "$KERNEL_IMG" "${ISO_DIR}/live/vmlinuz"
cp "$INITRD_IMG" "${ISO_DIR}/live/initrd.img"

mksquashfs "$ROOTFS_DIR" "${ISO_DIR}/live/filesystem.squashfs" -comp xz -e boot

cat > "${ISO_DIR}/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=5

menuentry "${OS_NAME} ${OS_VERSION} ${OS_EDITION} (${OS_CODENAME} - ${ARCH})" {
  linux /live/vmlinuz boot=live components quiet splash
  initrd /live/initrd.img
}

menuentry "${OS_NAME} - ICS Installer Service (TTY2)" {
  linux /live/vmlinuz boot=live components systemd.unit=ics-installer-service.service
  initrd /live/initrd.img
}
EOF

ISO_NAME="ICS-MinterOS-${OS_VERSION}-${OS_EDITION}-${OS_CODENAME}-${ARCH}.iso"
grub-mkrescue -o "${OUT_DIR}/${ISO_NAME}" "$ISO_DIR"
sha256sum "${OUT_DIR}/${ISO_NAME}" > "${OUT_DIR}/${ISO_NAME}.sha256"

echo "[ICS MinterOS] ISO generee: ${OUT_DIR}/${ISO_NAME}"
