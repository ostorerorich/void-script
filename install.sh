#!/usr/bin/env bash
set -euo pipefail

[[ -t 0 ]] || exec < /dev/tty

if [[ $EUID -ne 0 ]]; then
    echo "Error: ejecutá el script con sudo o como root."
    exit 1
fi

if [[ ! -d /sys/firmware/efi/efivars ]]; then
    echo "Error: el equipo no arrancó en modo UEFI."
    exit 1
fi

if ! ping -c 1 -W 3 repo-fastly.voidlinux.org >/dev/null 2>&1; then
    echo "Error: sin conexión a internet. Conectate al Wi-Fi primero."
    exit 1
fi

MIRROR="https://repo-fastly.voidlinux.org/current"
PKGS="base-system btrfs-progs cryptsetup zramen limine efibootmgr NetworkManager elogind greetd tuigreet sudo linux-firmware-intel void-repo-nonfree"

echo ">>> Validando disponibilidad de paquetes en el repositorio..."
xbps-install -S -n -R "$MIRROR" $PKGS >/dev/null

echo "=== Discos disponibles ==="
lsblk -d -p -n -o NAME,SIZE,MODEL
echo ""
read -rp "Disco a instalar (ej. /dev/sda o /dev/nvme0n1): " DISK
if [[ ! -b "$DISK" ]]; then
    echo "Error: '$DISK' no es un disco válido."
    exit 1
fi

if [[ "$DISK" == *"nvme"* || "$DISK" == *"mmcblk"* ]]; then
    PART1="${DISK}p1"
    PART2="${DISK}p2"
else
    PART1="${DISK}1"
    PART2="${DISK}2"
fi

read -rp "Nombre de tu usuario (minúsculas, sin espacios): " USERNAME
if [[ ! "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    echo "Error: nombre de usuario inválido."
    exit 1
fi

read -rp "Hostname [void-laptop]: " HOSTNAME
HOSTNAME=${HOSTNAME:-void-laptop}

echo ""
echo "ADVERTENCIA: Se borrarán TODOS los datos de $DISK ($PART1 y $PART2)."
read -rp "Escribí YES en mayúsculas para continuar: " CONFIRM
if [[ "$CONFIRM" != "YES" ]]; then
    echo "Instalación cancelada."
    exit 1
fi

# --- 1. Limpieza y particionado GPT ---
echo ">>> Limpiando montajes previos y particionando $DISK..."
umount -R /mnt 2>/dev/null || true
cryptsetup close cryptroot 2>/dev/null || true
wipefs -af "$DISK" >/dev/null 2>&1 || true

sfdisk --wipe always --wipe-partitions always "$DISK" <<EOF
label: gpt
size=1G, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
EOF
partprobe "$DISK"
udevadm settle

# --- 2. EFI, LUKS2 y subvolúmenes Btrfs ---
echo ">>> Formateando partición EFI ($PART1)..."
mkfs.vfat -F32 "$PART1"

echo ">>> Cifrando $PART2 con LUKS2 (escribí YES y tu contraseña de disco)..."
cryptsetup luksFormat --type luks2 "$PART2"
echo ">>> Abriendo contenedor cifrado..."
cryptsetup open "$PART2" cryptroot

echo ">>> Creando Btrfs y subvolúmenes (@, @home, @log, @pkg)..."
mkfs.btrfs -f -L root /dev/mapper/cryptroot
mount /dev/mapper/cryptroot /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@log
btrfs subvolume create /mnt/@pkg
umount /mnt

# --- 3. Montaje e instalación base ---
echo ">>> Montando subvolúmenes y partición EFI..."
BTRFS_OPTS="rw,noatime,compress=zstd:1,space_cache=v2,discard=async"
mount -o "${BTRFS_OPTS},subvol=@" /dev/mapper/cryptroot /mnt
mkdir -p /mnt/boot /mnt/home /mnt/var/log /mnt/var/cache/xbps
mount -o "${BTRFS_OPTS},subvol=@home" /dev/mapper/cryptroot /mnt/home
mount -o "${BTRFS_OPTS},subvol=@log" /dev/mapper/cryptroot /mnt/var/log
mount -o "${BTRFS_OPTS},subvol=@pkg" /dev/mapper/cryptroot /mnt/var/cache/xbps
mount "$PART1" /mnt/boot

if ! mountpoint -q /mnt/boot; then
    echo "Error: /mnt/boot no quedó montado."
    exit 1
fi

mkdir -p /mnt/var/db/xbps/keys
cp /var/db/xbps/keys/* /mnt/var/db/xbps/keys/

echo ">>> Instalando sistema base desde mirror Fastly..."
XBPS_ARCH=x86_64 xbps-install -Sy -r /mnt -R "$MIRROR" $PKGS

echo ">>> Generando /etc/fstab..."
xgenfstab -U /mnt > /mnt/etc/fstab
sed -i 's/,subvolid=[0-9]*//' /mnt/etc/fstab

LUKS_UUID=$(blkid -s UUID -o value "$PART2")
if [[ -z "$LUKS_UUID" ]]; then
    echo "Error: no se pudo obtener el UUID de $PART2."
    exit 1
fi

# --- 4. Configuración interna en chroot ---
cat << 'EOF' > /mnt/root/chroot-setup.sh
#!/usr/bin/env bash
set -euo pipefail

DISK="$1"
LUKS_UUID="$2"
USERNAME="$3"
HOSTNAME="$4"

if ! mountpoint -q /boot; then
    echo "Error: /boot no está montado dentro de chroot."
    exit 1
fi

echo ">>> Fijando mirror Fastly e instalando intel-ucode..."
mkdir -p /etc/xbps.d
cp /usr/share/xbps.d/*-repository-*.conf /etc/xbps.d/
sed -i 's|https://repo-default.voidlinux.org|https://repo-fastly.voidlinux.org|g' /etc/xbps.d/*-repository-*.conf
xbps-install -Sy intel-ucode

echo ">>> Configurando hostname, zona horaria y shell..."
echo "$HOSTNAME" > /etc/hostname
ln -sf /usr/share/zoneinfo/America/Argentina/Buenos_Aires /etc/localtime
chsh -s /bin/bash root

echo ">>> Ingresá la contraseña para ROOT:"
passwd

useradd -m -G wheel,video,audio,input,network -s /bin/bash "$USERNAME"
echo ">>> Ingresá la contraseña para $USERNAME:"
passwd "$USERNAME"

mkdir -p /etc/sudoers.d
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/wheel
chmod 440 /etc/sudoers.d/wheel
visudo -c

echo ">>> Configurando zramen..."
cat << ZCONF > /etc/sv/zramen/conf
export ZRAM_COMP_ALGORITHM="zstd"
export ZRAM_SIZE=100
ZCONF
mkdir -p /etc/sysctl.d
echo "vm.swappiness=180" > /etc/sysctl.d/99-zram.conf

echo ">>> Configurando greetd + tuigreet en TTY2..."
mkdir -p /etc/greetd
cat << GCONF > /etc/greetd/config.toml
[terminal]
vt = 2

[default_session]
command = "tuigreet --time --remember --cmd /bin/bash"
user = "_greeter"
GCONF

echo ">>> Habilitando servicios en runit..."
rm -f /etc/runit/runsvdir/default/agetty-tty2
ln -sf /etc/sv/dbus /etc/runit/runsvdir/default/
ln -sf /etc/sv/NetworkManager /etc/runit/runsvdir/default/
ln -sf /etc/sv/zramen /etc/runit/runsvdir/default/
ln -sf /etc/sv/greetd /etc/runit/runsvdir/default/

echo ">>> Configurando dracut y /etc/crypttab para LUKS2 + Btrfs..."
mkdir -p /etc/dracut.conf.d
echo 'add_dracutmodules+=" crypt dm btrfs "' > /etc/dracut.conf.d/10-crypt.conf
echo "luks-${LUKS_UUID} UUID=${LUKS_UUID} none luks,discard" > /etc/crypttab

echo ">>> Instalando bootloader Limine en /EFI/BOOT..."
mkdir -p /boot/EFI/BOOT /etc/kernel.d/post-install /etc/kernel.d/post-remove
cp /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI
efibootmgr --create --disk "$DISK" --part 1 --label "Void Linux" --loader '\EFI\BOOT\BOOTX64.EFI' || true

cat << 'LCONF' > /etc/kernel.d/post-install/50-limine
#!/bin/sh
LUKS_UUID=$(awk '/^luks-/{sub("UUID=","",$2); print $2; exit}' /etc/crypttab)
mkdir -p /boot/EFI/BOOT
cp /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI

cat << CONF > /boot/limine.conf
timeout: 3
CONF

for kernel in $(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V -r); do
    VER="${kernel#/boot/vmlinuz-}"
    cat << CONF >> /boot/limine.conf

/Void Linux (${VER})
    protocol: linux
    path: boot():/vmlinuz-${VER}
    module_path: boot():/initramfs-${VER}.img
    cmdline: rd.luks.uuid=${LUKS_UUID} rd.luks.allow-discards root=/dev/mapper/luks-${LUKS_UUID} rootflags=subvol=@ noresume loglevel=3 rw
CONF
done

cp /boot/limine.conf /boot/EFI/BOOT/limine.conf
LCONF

chmod +x /etc/kernel.d/post-install/50-limine
ln -sf ../post-install/50-limine /etc/kernel.d/post-remove/50-limine

echo ">>> Generando initramfs y limine.conf..."
xbps-reconfigure -fa

echo ">>> Verificando EFI/BOOT, initramfs y configuración de arranque..."
test -f /boot/EFI/BOOT/BOOTX64.EFI
test -f /boot/EFI/BOOT/limine.conf
grep -q "rd.luks.uuid=${LUKS_UUID}" /boot/limine.conf
LATEST_INITRD=$(ls -1t /boot/initramfs-*.img | head -n1)
INITRD_LIST=$(lsinitrd "$LATEST_INITRD")
grep -q "crypt" <<<"$INITRD_LIST"
grep -q "btrfs" <<<"$INITRD_LIST"
EOF

chmod +x /mnt/root/chroot-setup.sh
xchroot /mnt /bin/bash /root/chroot-setup.sh "$DISK" "$LUKS_UUID" "$USERNAME" "$HOSTNAME"
rm -f /mnt/root/chroot-setup.sh

# --- 5. Desmontaje final ---
echo ">>> Desmontando particiones y cerrando LUKS..."
umount -R /mnt
cryptsetup close cryptroot

echo ""
echo "=== Instalación finalizada correctamente ==="
echo "Ejecutá 'reboot' y retirá el pendrive."
