#!/usr/bin/env bash
# Instalador Gentoo amd64: BIOS/Legacy + Btrfs + OpenRC + KDE Plasma (Wayland)
# Executar como root no Live ISO do Gentoo. APAGA COMPLETAMENTE O DISCO ESCOLHIDO.
set -Eeuo pipefail
trap 'echo "ERRO na linha $LINENO. Instalação interrompida." >&2' ERR

MIRROR="https://distfiles.gentoo.org/releases/amd64/autobuilds"
M=/mnt/gentoo

die() { echo "ERRO: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "rode como root"
[[ $(uname -m) == x86_64 ]] || die "somente amd64"
[[ ! -d /sys/firmware/efi ]] || die "o Live ISO iniciou em UEFI. Reinicie em modo BIOS/Legacy"
for c in parted wipefs mkfs.vfat mkfs.btrfs btrfs wget gpg sha256sum chroot openssl; do
  command -v "$c" >/dev/null || die "falta o comando $c"
done
wget -q --spider "$MIRROR/" || die "sem internet (configure a rede no Live ISO)"

# ---------- Coleta de dados antes de modificar o disco ----------
echo "Discos disponíveis:"
lsblk -dpo NAME,SIZE,MODEL,TYPE | grep -E 'NAME|disk'
read -rp "Disco para instalar (ex: /dev/sda): " DISK
[[ -b $DISK && $(lsblk -dno TYPE "$DISK") == disk ]] || die "disco inválido"
(( $(blockdev --getsize64 "$DISK") >= 40*1024*1024*1024 )) || die "use um disco de 40 GB ou mais"

read -rp "Nome do computador [gentoo]: " HOST
HOST=${HOST:-gentoo}
[[ $HOST =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || die "hostname inválido"

read -rp "Nome do usuário: " USERNAME
[[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ && $USERNAME != root ]] || die "nome de usuário inválido"

while true; do
  read -rsp "Senha do usuário $USERNAME: " USER_PASS; echo
  (( ${#USER_PASS} >= 8 )) || { echo "Use pelo menos 8 caracteres."; continue; }
  read -rsp "Confirme a senha: " USER_PASS_CONFIRM; echo
  [[ $USER_PASS == "$USER_PASS_CONFIRM" ]] && break
  echo "As senhas não coincidem. Tente novamente."
done
USER_HASH=$(openssl passwd -6 "$USER_PASS")
unset USER_PASS USER_PASS_CONFIRM

# Fuso definido automaticamente; o timezone-data será instalado no Stage2.
TZONE="America/Manaus"
echo "Fuso horário configurado automaticamente: $TZONE"

echo
echo "!!! ATENÇÃO: TODO O CONTEÚDO DE $DISK SERÁ APAGADO, SEM VOLTA !!!"
lsblk -po NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT "$DISK"
read -rp "Digite APAGAR para continuar: " OK
[[ $OK == APAGAR ]] || die "cancelado, nada foi alterado"
! grep -qE '^/' <<<"$(lsblk -nro MOUNTPOINT "$DISK")" || die "há partições de $DISK montadas; desmonte antes"

# ---------- Particionamento MBR/BIOS ----------
wipefs -af "$DISK"
parted -s "$DISK" mklabel msdos \
  mkpart primary fat32 1MiB 1025MiB set 1 boot on \
  mkpart primary btrfs 1025MiB 100%
partprobe "$DISK"
udevadm settle
P=""
[[ $DISK =~ [0-9]$ ]] && P=p
BOOT="${DISK}${P}1"
ROOT="${DISK}${P}2"

mkfs.vfat -F32 -n BOOT "$BOOT"
mkfs.btrfs -f -L Gentoo "$ROOT"

mkdir -p "$M"
mount "$ROOT" "$M"
for s in @ @home @log @pkg; do btrfs subvolume create "$M/$s"; done
umount "$M"

O=compress=zstd
mount -o "$O,subvol=@" "$ROOT" "$M"
mkdir -p "$M"/{boot,home,var/log,var/cache}
mount -o "$O,subvol=@home" "$ROOT" "$M/home"
mount -o "$O,subvol=@log" "$ROOT" "$M/var/log"
mount -o "$O,subvol=@pkg" "$ROOT" "$M/var/cache"
mount "$BOOT" "$M/boot"

# ---------- Stage3 ----------
cd "$M"
REL=$(wget -qO- "$MIRROR/latest-stage3-amd64-desktop-openrc.txt" | awk '/\.tar\.xz/{print $1; exit}')
[[ -n $REL ]] || die "não foi possível localizar o Stage3 desktop-openrc"
FILE=${REL##*/}
wget "$MIRROR/$REL" "$MIRROR/$REL.asc" "$MIRROR/$REL.sha256"
grep -E "^[0-9a-f]{64} +$FILE\$" "$FILE.sha256" | sha256sum -c -
[[ -f /usr/share/openpgp-keys/gentoo-release.asc ]] || die "chave de assinatura do Gentoo ausente no Live ISO"
gpg --import /usr/share/openpgp-keys/gentoo-release.asc
gpg --verify "$FILE.asc" "$FILE"
tar xpf "$FILE" --xattrs-include='*.*' --numeric-owner -C "$M"
rm -f "$FILE" "$FILE.asc" "$FILE.sha256"

# ---------- Preparar chroot ----------
BOOT_UUID=$(blkid -s UUID -o value "$BOOT")
ROOT_UUID=$(blkid -s UUID -o value "$ROOT")
cat > "$M/etc/fstab" <<EOF_FSTAB
UUID=$ROOT_UUID /          btrfs $O,subvol=@      0 0
UUID=$ROOT_UUID /home      btrfs $O,subvol=@home  0 0
UUID=$ROOT_UUID /var/log   btrfs $O,subvol=@log   0 0
UUID=$ROOT_UUID /var/cache btrfs $O,subvol=@pkg   0 0
UUID=$BOOT_UUID /boot      vfat  defaults,noatime 0 2
EOF_FSTAB
printf 'DISK=%q\nHOST=%q\nUSERNAME=%q\nUSER_HASH=%q\nTZONE=%q\nROOT_UUID=%q\n' \
  "$DISK" "$HOST" "$USERNAME" "$USER_HASH" "$TZONE" "$ROOT_UUID" > "$M/root/vars.sh"
unset USER_HASH
cp -L /etc/resolv.conf "$M/etc/"
mount -t proc /proc "$M/proc"
mount --rbind /sys "$M/sys"
mount --make-rslave "$M/sys"
mount --rbind /dev "$M/dev"
mount --make-rslave "$M/dev"
mount --bind /run "$M/run"
mount --make-slave "$M/run"

# O Stage2 fica embutido entre marcadores e é extraído deste próprio arquivo.
# Isso evita depender de um heredoc externo enorme (que pode ser truncado ao copiar).
if false; then
# BEGIN_STAGE2_PAYLOAD
#!/usr/bin/env bash
set -Eeuo pipefail
trap 'echo "ERRO no chroot, linha $LINENO." >&2' ERR
set +u
source /etc/profile
set -u
source /root/vars.sh

E="emerge --verbose --autounmask=y --autounmask-write=y --autounmask-continue=y --autounmask-keep-keywords=n"
BIN="$E --getbinpkg=y --usepkg=y"

mkdir -p /etc/portage/{package.use,package.license,package.accept_keywords}
emerge-webrsync
getuto

# Usa todos os processadores lógicos disponíveis para o processo.
JOBS=$(nproc)
(( JOBS > 0 )) || JOBS=1
cat >> /etc/portage/make.conf <<EOF_MAKE

MAKEOPTS="-j$JOBS"
L10N="pt-BR"
GRUB_PLATFORMS="pc"
EOF_MAKE
echo "MAKEOPTS configurado para usar $JOBS processadores."

echo "*/* @BINARY-REDISTRIBUTABLE" > /etc/portage/package.license/firmware

# Detecta GPUs PCI e habilita somente drivers Mesa de código aberto.
VIDEO_CARDS=""
for dev in /sys/bus/pci/devices/*; do
  [[ -r "$dev/class" && -r "$dev/vendor" ]] || continue
  class=$(<"$dev/class")
  [[ $class == 0x03* ]] || continue
  vendor=$(<"$dev/vendor")
  case "$vendor" in
    0x8086) VIDEO_CARDS+=" iris crocus i965 intel" ;;             # Intel
    0x1002) VIDEO_CARDS+=" radeonsi r600 r300" ;;                # AMD/ATI
    0x10de) VIDEO_CARDS+=" nouveau" ;;                           # NVIDIA livre
    0x1af4|0x15ad|0x80ee) VIDEO_CARDS+=" virgl" ;;               # VMs
  esac
done
# Fallback amplo, mas ainda exclusivamente livre, para controladoras não identificadas.
if [[ -z ${VIDEO_CARDS// /} ]]; then
  VIDEO_CARDS="iris crocus i965 intel radeonsi r600 r300 nouveau virgl"
fi
VIDEO_CARDS=$(xargs <<<"$VIDEO_CARDS")
echo "VIDEO_CARDS=\"$VIDEO_CARDS\"" >> /etc/portage/make.conf
printf 'Drivers gráficos livres habilitados: %s\n' "$VIDEO_CARDS"

# Locale, fuso, teclado us-acentos e hostname.
printf 'en_US.UTF-8 UTF-8\npt_BR.UTF-8 UTF-8\n' > /etc/locale.gen
locale-gen
echo 'LANG="pt_BR.UTF-8"' > /etc/env.d/02locale
ln -sf "/usr/share/zoneinfo/$TZONE" /etc/localtime
echo "$TZONE" > /etc/timezone
cat > /etc/conf.d/keymaps <<'EOF_KEYMAP'
keymap="us-acentos"
EOF_KEYMAP
cat > /etc/conf.d/hostname <<EOF_HOST
hostname="$HOST"
EOF_HOST
cat > /etc/hosts <<EOF_HOSTS
127.0.0.1 localhost
::1       localhost
127.0.1.1 $HOST.localdomain $HOST
EOF_HOSTS
env-update

# ---------- Kernel, firmware, bootloader e ferramentas base ----------
echo "sys-kernel/installkernel grub dracut" > /etc/portage/package.use/installkernel
mkdir -p /etc/dracut.conf.d
cat > /etc/dracut.conf.d/gentoo.conf <<EOF_DRACUT
hostonly="no"
add_dracutmodules+=" btrfs "
kernel_cmdline="root=UUID=$ROOT_UUID rootflags=subvol=@"
EOF_DRACUT

$BIN sys-kernel/linux-firmware sys-boot/grub sys-kernel/installkernel \
  sys-kernel/gentoo-kernel-bin sys-fs/btrfs-progs sys-fs/dosfstools \
  sys-libs/timezone-data net-misc/networkmanager app-admin/sudo app-admin/sysklogd \
  net-misc/chrony app-editors/nano sys-apps/dbus sys-auth/elogind

grub-install --target=i386-pc "$DISK"
grub-mkconfig -o /boot/grub/grub.cfg

# ---------- KDE Plasma + Wayland + SDDM ----------
# O greeter do SDDM fica no Xorg padrão; a sessão do usuário será Plasma Wayland.
cat > /etc/portage/package.use/desktop <<'EOF_USE'
media-video/pipewire sound-server
kde-plasma/plasma-meta sddm
kde-plasma/plasma-login-sessions wayland -X
media-libs/mesa vulkan
EOF_USE

eselect profile set default/linux/amd64/23.0/desktop/plasma
$BIN --update --deep --newuse @world

$BIN x11-base/xorg-server gui-apps/sddm gui-libs/display-manager-init \
  kde-plasma/plasma-meta kde-apps/konsole kde-apps/dolphin \
  kde-apps/kate kde-apps/ark media-video/pipewire media-video/wireplumber \
  media-libs/mesa media-libs/libglvnd media-libs/vulkan-loader \
  media-fonts/noto media-fonts/noto-emoji

# ---------- Usuário, permissões e senhas ----------
useradd -m -G wheel -s /bin/bash "$USERNAME"
usermod -p "$USER_HASH" "$USERNAME"
for g in audio video usb input plugdev; do
  getent group "$g" >/dev/null && gpasswd -a "$USERNAME" "$g" || true
done

echo "Defina agora a senha da conta root:"
until passwd root; do :; done
printf '%s\n' '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel
visudo -cf /etc/sudoers.d/wheel

# ---------- Teclado: console, greeter SDDM e sessão KDE ----------
rc-update add keymaps boot
mkdir -p /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/00-keyboard.conf <<'EOF_XKB'
Section "InputClass"
    Identifier "US International (us-acentos)"
    MatchIsKeyboard "on"
    Option "XkbLayout" "us"
    Option "XkbVariant" "intl"
EndSection
EOF_XKB

H="/home/$USERNAME"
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

# ---------- SDDM e serviços OpenRC ----------
usermod -aG video sddm
mkdir -p /etc/conf.d
cat > /etc/conf.d/display-manager <<'EOF_DM'
CHECKVT=7
DISPLAYMANAGER="sddm"
EOF_DM

# Não forçar o greeter em Wayland: SDDM usa o backend padrão estável (X11).
# A sessão Plasma Wayland é disponibilizada pelo pacote plasma-login-sessions.
rc-update add elogind boot
for s in dbus NetworkManager display-manager sysklogd chronyd local; do
  rc-update add "$s" default
done

# OpenRC user services para áudio, se suportados pela versão do Stage3.
if su - "$USERNAME" -s /bin/bash -c \
  'rc-update --user add dbus default && rc-update --user add pipewire default && rc-update --user add pipewire-pulse default && rc-update --user add wireplumber default' \
  >/dev/null 2>&1; then
  # KDE/OpenRC: aponta o D-Bus de sessão para o socket criado pelo serviço de usuário.
  mkdir -p /etc/profile.d
  cat > /etc/profile.d/zz-dbus-user-session.sh <<'EOF_DBUS'
#!/bin/sh
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -n "${XDG_RUNTIME_DIR:-}" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
fi
EOF_DBUS
  chmod 644 /etc/profile.d/zz-dbus-user-session.sh
  # Evita iniciar um segundo PipeWire pelo autostart global do Gentoo.
  mkdir -p "$H/.config/autostart"
  if [[ -f /etc/xdg/autostart/pipewire.desktop ]]; then
    cp /etc/xdg/autostart/pipewire.desktop "$H/.config/autostart/pipewire.desktop"
    grep -q '^Hidden=' "$H/.config/autostart/pipewire.desktop" \
      && sed -i 's/^Hidden=.*/Hidden=true/' "$H/.config/autostart/pipewire.desktop" \
      || echo 'Hidden=true' >> "$H/.config/autostart/pipewire.desktop"
  fi
fi

# zram como swap, inicializado no boot.
mkdir -p /etc/local.d
cat > /etc/local.d/zram.start <<'EOF_ZRAM'
#!/bin/sh
set -eu

# Cria uma área de swap comprimida de exatamente 4 GiB.
modprobe zram
if ! command -v zramctl >/dev/null 2>&1; then
    echo "ERRO: zramctl não encontrado; não foi possível configurar a swap zram." >&2
    exit 1
fi

dev=$(zramctl --find --size 4G --algorithm zstd)
mkswap "$dev"
swapon --priority 100 "$dev"
echo "Swap zram de 4 GiB ativada em $dev."
EOF_ZRAM
chmod +x /etc/local.d/zram.start

# Garante diretórios e permissões finais do usuário.
chown -R "$USERNAME:$USERNAME" "$H"

# Gera novamente o menu GRUB após a instalação do kernel binário.
grub-mkconfig -o /boot/grub/grub.cfg

# Informações úteis para o primeiro boot.
echo
echo "Instalação configurada: KDE Plasma + Wayland, SDDM, OpenRC e drivers gráficos livres."
echo "Usuário criado: $USERNAME"
echo "A sessão disponibilizada no SDDM será Plasma Wayland."
# END_STAGE2_PAYLOAD
fi

# Extrai apenas o conteúdo entre os marcadores, sem interpretar suas expansões aqui.
sed -n '/^# BEGIN_STAGE2_PAYLOAD$/,/^# END_STAGE2_PAYLOAD$/p' "$0" | sed '1d;$d' > "$M/root/stage2.sh"
[[ -s "$M/root/stage2.sh" ]] || die "não foi possível extrair o Stage2"
bash -n "$M/root/stage2.sh" || die "o script Stage2 contém erro de sintaxe"

chmod +x "$M/root/stage2.sh"
chroot "$M" /bin/bash /root/stage2.sh
rm -f "$M/root/stage2.sh" "$M/root/vars.sh"
cd /
umount -R "$M"
echo
echo "Instalação concluída. Remova o Live ISO e reinicie o computador."
