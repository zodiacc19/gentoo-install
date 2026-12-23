#!/usr/bin/env bash
# Instalador Gentoo amd64: UEFI/BIOS + Btrfs + OpenRC + KDE Plasma (Wayland)
# Execute como root no Live ISO do Gentoo. APAGA COMPLETAMENTE O DISCO ESCOLHIDO.
set -Eeuo pipefail

MIRROR="https://distfiles.gentoo.org/releases/amd64/autobuilds"
M=/mnt/gentoo
UNMOUNTED=0

die() { echo "ERRO: $*" >&2; exit 1; }
warn() { echo "AVISO: $*" >&2; }

unmount_all() {
  local d
  for d in "$M/run" "$M/dev" "$M/sys" "$M/proc" "$M/boot" "$M/var/cache" "$M/var/log" "$M/home" "$M"; do
    if mountpoint -q "$d" 2>/dev/null; then
      umount -R "$d" 2>/dev/null || umount -l "$d" 2>/dev/null || true
    fi
  done
}

cleanup() {
  local rc=$?
  trap - EXIT ERR
  set +e
  if [[ ${UNMOUNTED:-0} -eq 0 && -n ${M:-} ]]; then
    unmount_all >/dev/null 2>&1
  fi
  exit "$rc"
}

trap 'echo "ERRO na linha $LINENO. Instalação interrompida." >&2' ERR
trap cleanup EXIT

# ---------- Verificações iniciais ----------
[[ $EUID -eq 0 ]] || die "rode como root"
[[ $(uname -m) == x86_64 ]] || die "somente amd64"

if [[ -d /sys/firmware/efi ]]; then
  UEFI=1
  echo "Modo de boot detectado: UEFI (GPT + ESP)"
else
  UEFI=0
  echo "Modo de boot detectado: BIOS/Legacy (MBR)"
fi

for c in parted wipefs partprobe mkfs.vfat mkfs.btrfs btrfs wget gpg sha256sum \
  chroot openssl blockdev blkid lsblk udevadm mountpoint tar xz \
  nproc awk sed grep install readlink sync reboot; do
  command -v "$c" >/dev/null 2>&1 || die "falta o comando $c"
done

wget -q --spider --timeout=20 --tries=2 \
  "$MIRROR/latest-stage3-amd64-desktop-openrc.txt" \
  || die "sem internet (configure a rede no Live ISO)"

# ---------- Coleta de dados antes de modificar o disco ----------
echo
echo "Discos disponíveis:"
lsblk -dpo NAME,SIZE,MODEL,TYPE | awk 'NR==1 || $NF=="disk"'

read -rp "Disco para instalar (ex: /dev/sda ou /dev/nvme0n1): " DISK || die "entrada interrompida"
[[ -n ${DISK:-} && -b $DISK ]] || die "disco inválido"
DISK=$(readlink -f -- "$DISK")
[[ -b $DISK ]] || die "disco inválido"
[[ $(lsblk -dno TYPE "$DISK" | tr -d '[:space:]') == disk ]] || die "disco inválido"
(( $(blockdev --getsize64 "$DISK") >= 40*1024*1024*1024 )) || die "use um disco de 40 GB ou mais"

read -rp "Nome do computador [gentoo]: " HOST || die "entrada interrompida"
HOST=${HOST:-gentoo}
[[ $HOST =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || die "hostname inválido"

read -rp "Nome do usuário: " USERNAME || die "entrada interrompida"
[[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ && $USERNAME != root ]] || die "nome de usuário inválido"

while true; do
  read -rsp "Senha do usuário $USERNAME: " USER_PASS || die "entrada interrompida"
  echo
  (( ${#USER_PASS} >= 8 )) || { echo "Use pelo menos 8 caracteres."; continue; }
  read -rsp "Confirme a senha: " USER_PASS_CONFIRM || die "entrada interrompida"
  echo
  [[ $USER_PASS == "$USER_PASS_CONFIRM" ]] && break
  echo "As senhas não coincidem. Tente novamente."
done
USER_HASH=$(openssl passwd -6 "$USER_PASS")
unset USER_PASS USER_PASS_CONFIRM
[[ -n $USER_HASH ]] || die "falha ao gerar o hash da senha"

read -rp "Fuso horário [America/Manaus]: " TZONE || die "entrada interrompida"
TZONE=${TZONE:-America/Manaus}
[[ $TZONE =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]] || die "fuso horário inválido"
[[ -f /usr/share/zoneinfo/$TZONE ]] || die "fuso horário inexistente"

echo
echo "!!! ATENÇÃO: TODO O CONTEÚDO DE $DISK SERÁ APAGADO, SEM VOLTA !!!"
lsblk -po NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT "$DISK" || true
read -rp "Digite APAGAR para continuar: " OK || die "entrada interrompida"
[[ ${OK:-} == APAGAR ]] || die "cancelado, nada foi alterado"
if lsblk -nrpo MOUNTPOINT "$DISK" | grep -qE '^(/|\[SWAP\])'; then
  die "há partições de $DISK montadas ou em swap; desmonte/desative antes"
fi

# ---------- Particionamento: GPT+ESP (UEFI) ou MBR/BIOS ----------
echo "Particionando $DISK..."
wipefs -af "$DISK"
if (( UEFI )); then
  parted -s "$DISK" mklabel gpt \
    mkpart ESP fat32 1MiB 1025MiB \
    set 1 esp on \
    mkpart gentoo btrfs 1025MiB 100% \
    name 2 gentoo
else
  parted -s "$DISK" mklabel msdos \
    mkpart primary fat32 1MiB 1025MiB \
    set 1 boot on \
    mkpart primary btrfs 1025MiB 100%
fi
partprobe "$DISK" || true
udevadm settle

P=""
[[ $DISK =~ [0-9]$ ]] && P=p
BOOT_PART="${DISK}${P}1"
ROOT_PART="${DISK}${P}2"
for _ in {1..20}; do
  [[ -b $BOOT_PART && -b $ROOT_PART ]] && break
  sleep 0.5
done
[[ -b $BOOT_PART && -b $ROOT_PART ]] || die "as partições $BOOT_PART/$ROOT_PART não apareceram"

mkfs.vfat -F32 -n BOOT "$BOOT_PART"
mkfs.btrfs -f -L gentoo "$ROOT_PART"

BTRFS_OPTS="compress=zstd"
mkdir -p "$M"
mount -o "$BTRFS_OPTS" "$ROOT_PART" "$M"
for s in @ @home @log @pkg; do
  btrfs subvolume create "$M/$s"
done
umount "$M"

mount -o "$BTRFS_OPTS,subvol=@" "$ROOT_PART" "$M"
mkdir -p "$M"/{boot,home,var/log,var/cache,root,etc}
mount -o "$BTRFS_OPTS,subvol=@home" "$ROOT_PART" "$M/home"
mount -o "$BTRFS_OPTS,subvol=@log" "$ROOT_PART" "$M/var/log"
mount -o "$BTRFS_OPTS,subvol=@pkg" "$ROOT_PART" "$M/var/cache"
mount "$BOOT_PART" "$M/boot"

# ---------- Stage3 ----------
echo "Baixando o Stage3 desktop-openrc..."
REL=$(wget -qO- "$MIRROR/latest-stage3-amd64-desktop-openrc.txt" \
  | awk '/\.tar\.xz/{print $1; exit}')
[[ -n $REL ]] || die "não foi possível localizar o Stage3 desktop-openrc"
FILE=${REL##*/}

wget --progress=bar:force:noscroll -P "$M" "$MIRROR/$REL"
wget -q -P "$M" "$MIRROR/$REL.asc" "$MIRROR/$REL.sha256"

EXPECTED=$(awk -v f="$FILE" '$2 == f {print $1; exit}' "$M/$FILE.sha256")
[[ $EXPECTED =~ ^[0-9a-f]{64}$ ]] || die "hash SHA-256 do Stage3 não encontrado"
printf '%s  %s\n' "$EXPECTED" "$FILE" | (cd "$M" && sha256sum -c -)

[[ -f /usr/share/openpgp-keys/gentoo-release.asc ]] \
  || die "chave de assinatura do Gentoo ausente no Live ISO"
gpg --batch --import /usr/share/openpgp-keys/gentoo-release.asc
gpg --batch --verify "$M/$FILE.asc" "$M/$FILE"

echo "Extraindo o Stage3..."
tar xpf "$M/$FILE" --xattrs-include='*.*' --numeric-owner -C "$M"
rm -f "$M/$FILE" "$M/$FILE.asc" "$M/$FILE.sha256"

# ---------- Fstab, dados persistentes e preparação do chroot ----------
BOOT_UUID=$(blkid -s UUID -o value "$BOOT_PART")
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
[[ -n $BOOT_UUID && -n $ROOT_UUID ]] || die "não foi possível obter os UUIDs das partições"

cat > "$M/etc/fstab" <<EOF_FSTAB
UUID=$ROOT_UUID /          btrfs $BTRFS_OPTS,subvol=@      0 0
UUID=$ROOT_UUID /home      btrfs $BTRFS_OPTS,subvol=@home  0 0
UUID=$ROOT_UUID /var/log   btrfs $BTRFS_OPTS,subvol=@log   0 0
UUID=$ROOT_UUID /var/cache btrfs $BTRFS_OPTS,subvol=@pkg   0 0
UUID=$BOOT_UUID /boot      vfat  defaults,noatime          0 2
EOF_FSTAB

mkdir -p "$M/root"
printf 'DISK=%q\nUEFI=%q\nHOST=%q\nUSERNAME=%q\nUSER_HASH=%q\nTZONE=%q\nROOT_UUID=%q\nBOOT_UUID=%q\n' \
  "$DISK" "$UEFI" "$HOST" "$USERNAME" "$USER_HASH" "$TZONE" "$ROOT_UUID" "$BOOT_UUID" \
  > "$M/root/vars.sh"
chmod 600 "$M/root/vars.sh"
unset USER_HASH

[[ -e /etc/resolv.conf ]] || die "Live ISO sem /etc/resolv.conf"
cp -L /etc/resolv.conf "$M/etc/resolv.conf"

mount -t proc /proc "$M/proc"
mount --rbind /sys "$M/sys"
mount --make-rslave "$M/sys"
mount --rbind /dev "$M/dev"
mount --make-rslave "$M/dev"
mount --bind /run "$M/run"
mount --make-slave "$M/run"

cat > "$M/root/stage2.sh" <<'CHROOT'
#!/usr/bin/env bash
set -Eeuo pipefail
trap 'echo "ERRO no chroot, linha $LINENO. Instalação interrompida." >&2' ERR

set +u
source /etc/profile
set -u
source /root/vars.sh

die() { echo "ERRO: $*" >&2; exit 1; }
warn() { echo "AVISO: $*" >&2; }

EMERGE=(emerge --verbose --autounmask=y --autounmask-write=y --autounmask-continue=y --autounmask-keep-keywords=n)
BIN=("${EMERGE[@]}" --getbinpkg=y --usepkg=y)

enable_system_service() {
  local svc=$1 level=$2
  [[ -x "/etc/init.d/$svc" ]] || die "serviço $svc não encontrado em /etc/init.d"
  if [[ ! -e "/etc/runlevels/$level/$svc" ]]; then
    rc-update add "$svc" "$level"
  fi
  [[ -e "/etc/runlevels/$level/$svc" ]] || die "falha ao ativar $svc em $level"
}

set_conf_line() {
  local file=$1 key=$2 value=$3
  if [[ -f $file ]]; then
    if grep -q "^${key}=" "$file"; then
      sed -i "s|^${key}=.*|${key}=\"${value}\"|" "$file"
    else
      printf '%s="%s"\n' "$key" "$value" >> "$file"
    fi
  else
    printf '%s="%s"\n' "$key" "$value" > "$file"
  fi
}

echo "==> Atualizando o Portage e as chaves de verificação..."
mkdir -p /etc/portage/package.use /etc/portage/package.license \
  /etc/portage/package.accept_keywords /etc/portage/package.mask /etc/portage/package.unmask
emerge-webrsync
getuto

echo "==> Configurando perfil Plasma, MAKEOPTS e flags..."
eselect profile set default/linux/amd64/23.0/desktop/plasma
if ! readlink -f /etc/portage/make.profile | grep -q '/profiles/default/linux/amd64/23.0/desktop/plasma$'; then
  die "não foi possível selecionar o perfil plasma"
fi

JOBS=$(nproc)
(( JOBS > 0 )) || JOBS=1
VIDEO_CARDS_LIST="amdgpu fbdev intel nouveau radeon radeonsi vesa"
cat >> /etc/portage/make.conf <<EOF_MAKE

# --- Configurações do instalador Gentoo KDE ---
MAKEOPTS="-j$JOBS"
GRUB_PLATFORMS="efi-64 pc"
INPUT_DEVICES="libinput"
VIDEO_CARDS="$VIDEO_CARDS_LIST"
EOF_MAKE
echo "MAKEOPTS configurado para usar $JOBS processadores."
echo "Drivers gráficos livres habilitados: $VIDEO_CARDS_LIST"

echo "*/* @BINARY-REDISTRIBUTABLE" > /etc/portage/package.license/firmware
cat > /etc/portage/package.use/gentoo-installer <<'EOF_USE'
sys-kernel/installkernel grub dracut
sys-apps/openrc pam
sys-auth/pambase elogind -systemd
sys-kernel/linux-firmware redistributable initramfs
media-video/pipewire sound-server
media-libs/mesa vulkan
x11-base/xorg-server xorg
kde-plasma/plasma-meta -X sddm
kde-plasma/plasma-login-sessions wayland -X
EOF_USE

echo "==> Instalando base, rede, áudio, boot e ambiente gráfico (binários primeiro)..."
"${BIN[@]}" \
  sys-boot/grub \
  sys-kernel/installkernel \
  sys-kernel/linux-firmware \
  sys-fs/btrfs-progs \
  sys-fs/dosfstools \
  net-misc/networkmanager \
  net-wireless/wpa_supplicant \
  app-admin/sudo \
  app-admin/sysklogd \
  net-misc/chrony \
  app-editors/nano \
  sys-apps/dbus \
  sys-auth/elogind \
  sys-apps/openrc \
  sys-auth/pambase \
  gui-libs/display-manager-init \
  x11-base/xorg-server \
  x11-base/xorg-drivers

echo "==> Configurando Dracut e GRUB..."
mkdir -p /etc/dracut.conf.d /etc/default
cat > /etc/dracut.conf.d/gentoo.conf <<EOF_DRACUT
hostonly="no"
add_dracutmodules+=" btrfs "
kernel_cmdline="root=UUID=$ROOT_UUID rootflags=subvol=@"
EOF_DRACUT

cat > /etc/default/grub <<EOF_GRUB
GRUB_DISTRIBUTOR="Gentoo"
GRUB_CMDLINE_LINUX_DEFAULT="quiet"
GRUB_CMDLINE_LINUX="root=UUID=$ROOT_UUID rootflags=subvol=@"
GRUB_TIMEOUT=5
GRUB_DISABLE_OS_PROBER=true
EOF_GRUB

echo "==> Instalando o kernel gentoo-kernel-bin e gerando o initramfs..."
"${BIN[@]}" sys-kernel/gentoo-kernel-bin
(( $(find /boot -maxdepth 1 -type f -name 'vmlinuz-*' | wc -l) > 0 )) \
  || die "kernel não encontrado em /boot"
(( $(find /boot -maxdepth 1 -type f -name 'initramfs-*.img' | wc -l) > 0 )) \
  || die "initramfs não encontrado em /boot"

echo "==> Instalando KDE Plasma Wayland, SDDM e aplicativos..."
"${BIN[@]}" \
  gui-apps/sddm \
  kde-plasma/plasma-meta \
  kde-plasma/plasma-login-sessions \
  kde-plasma/sddm-kcm \
  x11-terms/kitty \
  sys-block/partitionmanager \
  app-misc/fastfetch \
  kde-apps/konsole \
  kde-apps/dolphin \
  kde-apps/kate \
  kde-apps/ark \
  media-video/pipewire \
  media-video/wireplumber \
  media-libs/mesa \
  media-libs/fontconfig \
  media-libs/libglvnd \
  media-libs/vulkan-loader \
  media-fonts/noto \
  media-fonts/noto-emoji \
  media-sound/alsa-utils

for c in kitty fastfetch partitionmanager startplasma-wayland sddm wpa_supplicant; do
  command -v "$c" >/dev/null 2>&1 || die "comando $c não foi instalado"
done
[[ -f /usr/share/wayland-sessions/plasma.desktop ]] \
  || die "sessão Plasma Wayland (/usr/share/wayland-sessions/plasma.desktop) não encontrada"
grep -q '^Exec=.*startplasma-wayland' /usr/share/wayland-sessions/plasma.desktop \
  || die "a sessão Plasma Wayland não aponta para startplasma-wayland"
[[ -f /etc/sddm.conf.d/01gentoo.conf ]] \
  || die "configuração padrão do SDDM (sddm-gentoo-config) não encontrada"
grep -q '^DisplayServer=x11$' /etc/sddm.conf.d/01gentoo.conf \
  || die "o greeter do SDDM não está configurado em X11"

# ---------- Usuário, senhas e privilégios ----------
echo "==> Criando usuário, senhas e permissões..."
if id "$USERNAME" >/dev/null 2>&1; then
  die "o usuário $USERNAME já existe"
fi
getent group wheel >/dev/null 2>&1 || groupadd wheel
useradd -m -U -G wheel -s /bin/bash "$USERNAME"
usermod -p "$USER_HASH" "$USERNAME"
usermod -p "$USER_HASH" root

for g in wheel audio video render usb input plugdev pipewire; do
  if getent group "$g" >/dev/null 2>&1; then
    usermod -aG "$g" "$USERNAME"
  fi
done

H="$(getent passwd "$USERNAME" | cut -d: -f6)"
[[ -n $H && -d $H ]] || die "home de $USERNAME não encontrado"
[[ -n ${USER_HASH:-} ]] || die "hash do usuário ausente"

mkdir -p /etc/sudoers.d
printf '%s\n' '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/wheel
chown root:root /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel
if ! grep -qE '^[[:space:]]*[#@]includedir[[:space:]]+/etc/sudoers\.d' /etc/sudoers 2>/dev/null; then
  printf '\n@includedir /etc/sudoers.d\n' >> /etc/sudoers
fi
visudo -cf /etc/sudoers.d/wheel
visudo -cf /etc/sudoers

# ---------- Locale, fuso, teclado e hostname ----------
echo "==> Configurando locale, fuso horário, teclado e hostname..."
printf 'en_US.UTF-8 UTF-8\npt_BR.UTF-8 UTF-8\n' > /etc/locale.gen
locale-gen
printf 'LANG="pt_BR.UTF-8"\n' > /etc/env.d/02locale
ln -sf "/usr/share/zoneinfo/$TZONE" /etc/localtime
printf '%s\n' "$TZONE" > /etc/timezone
set_conf_line /etc/conf.d/keymaps keymap "us-acentos"
set_conf_line /etc/conf.d/hostname hostname "$HOST"
cat > /etc/hosts <<EOF_HOSTS
127.0.0.1 localhost
::1       localhost
127.0.1.1 $HOST.localdomain $HOST
EOF_HOSTS
env-update

mkdir -p /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/00-keyboard.conf <<'EOF_XKB'
Section "InputClass"
    Identifier "US International (us-acentos)"
    MatchIsKeyboard "on"
    Option "XkbModel" "pc105"
    Option "XkbLayout" "us"
    Option "XkbVariant" "intl"
EndSection
EOF_XKB

# ---------- KDE: teclado us-acentos para o usuário ----------
mkdir -p "$H/.config"
cat > "$H/.config/kxkbrc" <<'EOF_KXKB'
[Layout]
DisplayNames=
LayoutList=us
LayoutLoopCount=1
Model=pc105
Options=
ResetOldOptions=true
Use=true
VariantList=intl
EOF_KXKB
chown -R "$USERNAME:$USERNAME" "$H/.config"

# ---------- PAM, OpenRC, serviços de usuário e áudio ----------
echo "==> Configurando PAM, serviços OpenRC e serviços de usuário..."
grep -q 'pam_elogind.so' /etc/pam.d/system-login \
  || die "PAM: /etc/pam.d/system-login sem pam_elogind.so"
grep -q 'pam_openrc.so' /etc/pam.d/system-login \
  || die "PAM: /etc/pam.d/system-login sem pam_openrc.so"

enable_system_service elogind boot
enable_system_service keymaps boot
enable_system_service hostname boot
enable_system_service hwclock boot
for s in dbus NetworkManager display-manager sysklogd chronyd local; do
  enable_system_service "$s" default
done

if grep -q '^rc_autostart_user=' /etc/rc.conf; then
  sed -i 's/^rc_autostart_user=.*/rc_autostart_user="YES"/' /etc/rc.conf
else
  printf '\nrc_autostart_user="YES"\n' >> /etc/rc.conf
fi
grep -q '^rc_autostart_user="YES"' /etc/rc.conf \
  || die "não foi possível ativar rc_autostart_user"

UID_NUM=$(id -u "$USERNAME")
[[ $UID_NUM =~ ^[0-9]+$ ]] || die "UID inválido para $USERNAME"
install -d -m 0755 /run/user
XDG_RT="/run/user/$UID_NUM"
install -d -m 0700 -o "$USERNAME" -g "$USERNAME" "$XDG_RT"
install -d -m 0755 -o "$USERNAME" -g "$USERNAME" "$H/.config/rc/runlevels/default"

for svc in dbus pipewire pipewire-pulse wireplumber; do
  [[ -x "/etc/user/init.d/$svc" ]] \
    || die "serviço de usuário $svc ausente em /etc/user/init.d"
  runuser -u "$USERNAME" -- env \
    PATH="/usr/sbin:/usr/bin:/sbin:/bin" \
    HOME="$H" USER="$USERNAME" LOGNAME="$USERNAME" \
    XDG_RUNTIME_DIR="$XDG_RT" \
    rc-update --user add "$svc" default
  [[ -e "$H/.config/rc/runlevels/default/$svc" ]] \
    || die "não foi possível habilitar o serviço de usuário $svc"
done
rm -rf "$XDG_RT"

# Evita que o autostart global do Gentoo inicie um segundo PipeWire.
install -d -m 0755 -o "$USERNAME" -g "$USERNAME" "$H/.config/autostart"
for f in pipewire.desktop pipewire-pulse.desktop wireplumber.desktop; do
  src="/etc/xdg/autostart/$f"
  [[ -f $src ]] || continue
  dest="$H/.config/autostart/$f"
  cp "$src" "$dest"
  if grep -q '^Hidden=' "$dest"; then
    sed -i 's/^Hidden=.*/Hidden=true/' "$dest"
  else
    sed -i '/^\[Desktop Entry\]/a Hidden=true' "$dest"
  fi
  grep -q '^Hidden=true' "$dest" || printf '\nHidden=true\n' >> "$dest"
done

cat > /etc/profile.d/zz-xdg-session.sh <<'EOF_SESSION'
# Fallback para shells de login quando a sessão não exportou as variáveis.
if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
    _uid=$(id -u)
    if [ -d "/run/user/${_uid}" ]; then
        XDG_RUNTIME_DIR="/run/user/${_uid}"
        export XDG_RUNTIME_DIR
    fi
    unset _uid
fi
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -S "${XDG_RUNTIME_DIR}/bus" ]; then
    DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
    export DBUS_SESSION_BUS_ADDRESS
fi
EOF_SESSION
chmod 644 /etc/profile.d/zz-xdg-session.sh

# ---------- SDDM ----------
echo "==> Configurando SDDM e sessão Plasma Wayland..."
id sddm >/dev/null 2>&1 || die "usuário sddm não encontrado"
for g in video render; do
  if getent group "$g" >/dev/null 2>&1; then
    usermod -aG "$g" sddm
  fi
done

SDDM_HOME=$(getent passwd sddm | cut -d: -f6)
[[ -n $SDDM_HOME ]] || SDDM_HOME=/var/lib/sddm
install -d -m 0750 -o sddm -g sddm "$SDDM_HOME"
cat > "$SDDM_HOME/state.conf" <<EOF_SDDM
[Last]
Session=plasma.desktop
User=$USERNAME
EOF_SDDM
chown sddm:sddm "$SDDM_HOME/state.conf"
chmod 0600 "$SDDM_HOME/state.conf"

cat > /etc/conf.d/display-manager <<'EOF_DM'
CHECKVT=7
DISPLAYMANAGER="sddm"
EOF_DM

if [[ -e /usr/share/xsessions/plasmax11.desktop ]]; then
  echo "AVISO: sessão X11 do Plasma ainda presente; a sessão padrão continuará sendo Plasma Wayland." >&2
fi

# ---------- zram 4 GiB ----------
echo "==> Configurando swap zram de 4 GiB..."
mkdir -p /etc/local.d
cat > /etc/local.d/zram.start <<'EOF_ZRAM'
#!/bin/sh
set -eu

modprobe zram
if ! command -v zramctl >/dev/null 2>&1; then
    echo "ERRO: zramctl não encontrado; não foi possível configurar a swap zram." >&2
    exit 1
fi

dev=$(zramctl --find --size 4G --algorithm zstd) || dev=$(zramctl --find --size 4G)
[ -n "$dev" ] || { echo "ERRO: não foi possível criar o dispositivo zram." >&2; exit 1; }
mkswap "$dev"
swapon --priority 100 "$dev"
echo "Swap zram de 4 GiB ativada em $dev."
EOF_ZRAM
chmod 0755 /etc/local.d/zram.start

# ---------- JetBrainsMono Nerd Font ----------
echo "==> Instalando a fonte JetBrainsMono Nerd Font..."
FONT_URL="https://github.com/ryanoasis/nerd-fonts/releases/download/v3.5.1/JetBrainsMono.tar.xz"
FONT_SHA256="04d5e8f903693f9dd13e16f867e994834e681eb3c72c0d337a770dcda09010cf"
FONT_TMP="/tmp/JetBrainsMono-nerd-font"
rm -rf "$FONT_TMP"
mkdir -p "$FONT_TMP/extract"
archive="$FONT_TMP/JetBrainsMono.tar.xz"
wget -q -O "$archive" "$FONT_URL"
printf '%s  %s\n' "$FONT_SHA256" "$archive" | sha256sum -c -
tar -xf "$archive" -C "$FONT_TMP/extract"
install -d -m 0755 /usr/share/fonts/JetBrainsMono
font_count=0
while IFS= read -r -d '' font; do
  install -m 0644 "$font" "/usr/share/fonts/JetBrainsMono/$(basename "$font")"
  font_count=$((font_count + 1))
done < <(find "$FONT_TMP/extract" -type f -iname '*.ttf' -print0)
(( font_count > 0 )) || die "nenhum arquivo .ttf encontrado no pacote JetBrainsMono"
rm -rf "$FONT_TMP"
command -v fc-cache >/dev/null 2>&1 || die "fc-cache não encontrado"
fc-cache -f
echo "JetBrainsMono Nerd Font instalada ($font_count arquivos .ttf)."

# ---------- Verificações finais e permissões ----------
chown -R -h "$USERNAME:$USERNAME" "$H"
chmod 700 "$H"

for g in wheel audio video pipewire; do
  getent group "$g" >/dev/null 2>&1 || die "grupo $g não existe"
  id -nG "$USERNAME" | tr ' ' '\n' | grep -qx "$g" \
    || die "usuário $USERNAME não pertence ao grupo $g"
done

[[ -e /etc/runlevels/boot/elogind ]] || die "elogind não está no runlevel boot"
for s in dbus NetworkManager display-manager sysklogd chronyd local; do
  [[ -e "/etc/runlevels/default/$s" ]] || die "$s não está no runlevel default"
done
[[ -x /etc/local.d/zram.start ]] || die "script zram.start não está executável"
[[ -f "$SDDM_HOME/state.conf" ]] || die "state.conf do SDDM não encontrado"
grep -q '^Session=plasma.desktop$' "$SDDM_HOME/state.conf" || die "SDDM não está configurado para Plasma Wayland"
grep -Fqx "User=$USERNAME" "$SDDM_HOME/state.conf" || die "SDDM não está configurado com o usuário $USERNAME"

# ---------- GRUB ----------
echo "==> Instalando o GRUB no disco..."
if (( UEFI )); then
  if [[ -d /sys/firmware/efi/efivars ]] && ! mountpoint -q /sys/firmware/efi/efivars; then
    mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
  fi
  if ! grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=Gentoo --recheck; then
    warn "grub-install UEFI não conseguiu gravar a entrada NVRAM; usando instalação removível"
    grub-install --target=x86_64-efi --efi-directory=/boot --removable --recheck
  fi
  [[ -f /boot/EFI/Gentoo/grubx64.efi || -f /boot/EFI/BOOT/BOOTX64.EFI ]] \
    || die "GRUB EFI não encontrado na ESP"
else
  grub-install --target=i386-pc --recheck "$DISK"
fi
mkdir -p /boot/grub
grub-mkconfig -o /boot/grub/grub.cfg
grep -q "root=UUID=$ROOT_UUID" /boot/grub/grub.cfg \
  || die "grub.cfg sem root=UUID=$ROOT_UUID"
grep -q 'rootflags=subvol=@' /boot/grub/grub.cfg \
  || die "grub.cfg sem rootflags=subvol=@"

echo "==> Configuração do Gentoo concluída."
CHROOT

chmod +x "$M/root/stage2.sh"
chroot "$M" /bin/bash /root/stage2.sh
rm -f "$M/root/stage2.sh" "$M/root/vars.sh"

cd /
unmount_all
if mountpoint -q "$M" || awk -v m="$M" '$2 == m || index($2, m "/") == 1 {found=1} END {exit(found ? 0 : 1)}' /proc/mounts; then
  die "não foi possível desmontar todas as montagens de $M"
fi
UNMOUNTED=1
sync

echo
while true; do
  if ! read -rp "Instalação concluída. Remova o Live ISO e pressione y para reiniciar: " REBOOT; then
    echo
    die "entrada interrompida; reinicie manualmente."
  fi
  case "$REBOOT" in
    y|Y) break ;;
    *) echo "Digite y para reiniciar." ;;
  esac
done
echo "Reiniciando..."
reboot
