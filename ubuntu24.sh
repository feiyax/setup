#!/bin/bash
set -ex

export RELEASE="noble"
export EFISIZE=512MiB
export SWAPSIZE=64GiB
export BOOTSIZE=1GiB
# Leave empty to use all remaining disk space.
export ROOTSIZE=""
export MACHINE_NAME="whatever"
export USERNAME="whatever"
export TMPSIZE=16g
export ZFS_POOL_NAME="rpool"
export LUKS_ZPOOL_NAME="luks-zpool"
export LUKS_SWAP_NAME="luks-swap"
export GRUB_NAME="ubuntu-mt"
export DROPBEAR_PORT=10022
export OSUUID=$(dd if=/dev/urandom bs=1 count=100 2>/dev/null | tr -dc 'a-z0-9' | cut -c-6)
export ZFS_ROOT_DATASET_NAME="ROOT_${OSUUID}"
export ZFS_ROOT_DATASET="${ZFS_POOL_NAME}/${ZFS_ROOT_DATASET_NAME}"

SSH_AUTHORIZED_KEYS=(
    'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDrSNGz05WFjBafBQMRk9GeM7vxYFLkgK6jsEFbpnD2luy2naSExoQtzFt1kW3WWAJp7FOgEGoJxPO2dKZS9e9IZKZfYD+wtI5yHIvdJgl6PZ0ZXOML2qsXxGsZiozs1+WadkRfpn9fIfUNrMGonvu5QtNn37GxQHPY3pIj9QP9fh2IcewljmcwsY79V3EBJnTs83q4XPnoRdYCFbizNzkWLng0X1eiUHhkpSoYHnmwiwDg+EgVjCsqvLUa+wqSt4pPDjCt+j800TiAdM2o0CxfDXh+8h0MVpwIx9U/Fd8TtaxKYDHEyW6329jcbZg0NWyneWEaUQWlQkUcHEekLSXqVv7Oqet5mNcfMN5qtfymuEjH/K0ucLKCVxvprMHVMAntgVgNAssZzDC6kySW59B3ZjHUultk7vseR5nK35nnMrRjLTXcK6Vsz0fReJ/VWge8Wbz+0W3Xz7mPBDnIzjhnCt/3BI+DcnejM3Q36xR5DSb0/BFcb1OqqoEdVJCMHv4YZ1MkDn3TsDQdn29bluu7TK17mnoe4LTb+pcfAwuwvQwUQ/QSvGzgmb1I/9XzgilHEx4oR3DjwRPelT4PZuKkwyt+JL/LdXZcBw4Ye8QfTpTNkFcJ06PVOVrsKphfokKVS5cUe3UUWt8mEn2+dw1IETHUavEdBrTY3stQ0ArrFw== yax@Edward.local'
    'sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIKmQWMU5h3/B5VoaEey62/ixGffTT2HCJJR3NSwDN3NSAAAAD3NzaDpmeHVlLXl1Ymk1Yw== ssh:fxue-yubi5c'
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJVSFdHeV6eU+df0sFZWIc83ili5BoJ1OESGYks0sKLE fxue@testpi4'
)

export DISK=$(readlink -f "$1")

if echo $DISK | grep -q 'nvme' ; then
    export DISKPARTITION="${DISK}p"
else
    export DISKPARTITION="${DISK}"
fi

TMP_KEYFILE=$(sudo mktemp)

sudo swapoff --all


wipe_disk() {
    which blkdiscard
    which sgdisk
    # sudo blkdiscard --verbose --force "$DISK" || true
    which nvme || sudo apt install -y nvme-cli
    
    sleep 1
    sudo sgdisk --zap-all "$DISK"
}

partition_disk() {
    which partprobe || sudo apt install -y parted
    which sgdisk || sudo apt install -y gdisk

    sudo sgdisk --zap-all "$DISK"
    sudo sgdisk -n "1:1MiB:+${EFISIZE}" -t1:EF00 $DISK   # EFI System Partition
    sudo sgdisk -n "2::+${SWAPSIZE}" $DISK      # swap
    sudo sgdisk -n "3::+${BOOTSIZE}" $DISK      # boot
    if [ -n "${ROOTSIZE:-}" ]; then
        sudo sgdisk -n "4::+${ROOTSIZE}" "$DISK"          # root
    else
        sudo sgdisk -n "4::0" "$DISK"                    # root, remaining space
    fi
    sudo sgdisk --print "$DISK"

    sudo partprobe "$DISK"
}

format_disk() {

    which mkdosfs || sudo apt install -y dosfstools
    sudo mkdosfs -F 32 -s 1 -n EFI "${DISKPARTITION}1" <<< yes
    sudo mkfs.ext4 -L "boot" "${DISKPARTITION}3" <<< yes

    sudo cryptsetup luksFormat --type luks2 --sector-size 4096 --iter-time 2000 "${DISKPARTITION}4"
    sudo cryptsetup open --allow-discards "${DISKPARTITION}4" "$LUKS_ZPOOL_NAME"
    
    sudo zpool create \
        -o ashift=14 \
        -o autotrim=on \
        -O acltype=posixacl -O xattr=sa -O dnodesize=auto \
        -O compression=lz4 \
        -O dedup=verify \
        -O normalization=formD \
        -O relatime=on -O atime=off \
        -O canmount=off -O mountpoint=/ -R /mnt \
        "$ZFS_POOL_NAME" "/dev/mapper/${LUKS_ZPOOL_NAME}"

    sudo zfs create -o mountpoint=/ \
        -o com.ubuntu.zsys:bootfs=yes \
        -o com.ubuntu.zsys:last-used=$(date +%s) "$ZFS_ROOT_DATASET"

    sudo zfs create -o com.ubuntu.zsys:bootfs=no \
        "${ZFS_ROOT_DATASET}/var"
    sudo zfs create "${ZFS_ROOT_DATASET}/var/log"
    sudo zfs create "${ZFS_ROOT_DATASET}/var/lib"
    sudo zfs create "${ZFS_ROOT_DATASET}/var/lib/libvirt"
    sudo zfs create "${ZFS_ROOT_DATASET}/var/lib/docker"
    sudo zfs create "${ZFS_ROOT_DATASET}/var/lib/apt"
    sudo zfs create "${ZFS_ROOT_DATASET}/var/lib/dpkg"
    sudo zfs create "${ZFS_ROOT_DATASET}/var/snap"

        
    # grub's zfs probe script pukes when etc and usr are not in the same datasets
    # sudo zfs create -o com.ubuntu.zsys:bootfs=no \
    #     "${ZFS_ROOT_DATASET}/usr"
    # sudo zfs create -o com.ubuntu.zsys:bootfs=no \
    #     "${ZFS_ROOT_DATASET}/etc"

    sudo zfs create -o com.ubuntu.zsys:bootfs=no \
        "${ZFS_ROOT_DATASET}/home"
    
    sudo zfs create -o com.ubuntu.zsys:bootfs=no \
        "${ZFS_ROOT_DATASET}/opt"
}

uuid()
{
    [ -b "$1" ] && sudo blkid -o value --match-tag UUID "$1"
}

misc_mount()
{
    sudo mkdir -p /mnt/boot /mnt/root
    sudo mount "${DISKPARTITION}3" /mnt/boot

    sudo mkdir -p /mnt/boot/efi
    sudo mount "${DISKPARTITION}1" /mnt/boot/efi

    sudo mkdir -p /mnt/root
    sudo chmod 700 /mnt/root

    sudo mkdir -p /mnt/run
    sudo mount -t tmpfs tmpfs /mnt/run
    sudo mkdir -p /mnt/run/lock
    sudo mkdir -p /mnt/tmp
    sudo mount -t tmpfs tmpfs /mnt/tmp
}

fastest_mirror()
{
    which mirrorselect >> /dev/null || sudo snap install mirrorselect >> /dev/null
    mirrorselect --max 10 --country US 2>/dev/null | awk '{print $4}' | head -1
}

bootstrap_rootfs()
{
    which debootstrap || sudo apt install -y debootstrap
    sudo debootstrap "$RELEASE" /mnt "http://archive.ubuntu.com/ubuntu/"
}

fstab_setup()
{
    echo "UUID=$(uuid ${DISKPARTITION}3)    /boot       ext4    defaults,noatime,discard 0 0"
    echo "UUID=$(uuid ${DISKPARTITION}1)    /boot/efi   vfat    defaults,umask=0077 0 0"
    echo "tmpfs                             /tmp        tmpfs   rw,nodev,nosuid,size=${TMPSIZE} 0 0"
    echo "/dev/mapper/${LUKS_SWAP_NAME}             none        swap    defaults 0 0"
}

crypttab_setup()
{
    echo "$LUKS_ZPOOL_NAME     UUID=$(uuid ${DISKPARTITION}4) none            luks,discard,initramfs,tries=0"
    echo "$LUKS_SWAP_NAME      PARTUUID=$(blkid -o value --match-tag PARTUUID ${DISKPARTITION}2) /dev/urandom    swap,plain,offset=1024,cipher=aes-xts-plain64,size=512"
}

chroot_setup()
{
    sudo hostname "$MACHINE_NAME"
    hostname | sudo tee /mnt/etc/hostname

    printf "\n127.0.1.1       $MACHINE_NAME\n" | sudo tee -a /mnt/etc/hosts

    sudo mkdir -p /mnt/etc/apt/sources.list.d
    sudo cp /etc/apt/sources.list.d/ubuntu.sources /mnt/etc/apt/sources.list.d/ubuntu.sources

    fstab_setup | sudo tee -a /mnt/etc/fstab
    crypttab_setup | sudo tee -a /mnt/etc/crypttab

    sudo mount --make-private --rbind /dev  /mnt/dev
    sudo mount --make-private --rbind /proc /mnt/proc
    sudo mount --make-private --rbind /sys  /mnt/sys
}

pkg_setup()
{
    sudo chroot /mnt sh -c "export DEBIAN_FRONTEND=noninteractive && apt update && apt install -y \
        grub-efi-amd64 grub-efi-amd64-signed linux-image-generic-hwe-24.04 shim-signed \
        cryptsetup zfsutils-linux \
        cryptsetup-initramfs initramfs-tools zfs-initramfs tpm2-initramfs-tool \
        vim less tmux sudo wget curl coreutils grep sed moreutils openssh-server btrfs-progs lvm2 network-manager net-tools gdisk bash-completion "

    sudo sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin prohibit-password/' /mnt/etc/ssh/sshd_config

    sudo mkdir -p /mnt/root/.ssh
    printf '%s\n' "${SSH_AUTHORIZED_KEYS[@]}" | sudo tee -a /mnt/root/.ssh/authorized_keys
    sudo chmod 700 /mnt/root/.ssh
    sudo chmod 600 /mnt/root/.ssh/authorized_keys

    mkdir -p /mnt/etc/netplan/
    cat << 'EOF' | sudo tee /mnt/etc/netplan/01-netcfg.yaml
network:
  version: 2
  renderer: NetworkManager
EOF

}

custom_grub_entry()
{

    cat << 'EOF' >> /mnt/etc/grub.d/40_custom
menuentry "ZFS force import entry for first boot" {
    # Load modules for GPT and ext4
    insmod part_gpt
    insmod ext2

    # Set the root partition (respect to vmlinux and initrd) using FS UUID
    search --no-floppy --fs-uuid --set=root MY_BOOT_FS_UUID

    # linux kernel
    linux /vmlinuz console=tty1 console=ttyS0,115200n8 loglevel=7 root=ZFS=MY_ZFS_ROOT_DATASET zfsforce=1 rootdelay=10

    # early userspace ramdisk
    initrd /initrd.img
}
EOF

sed "s|MY_BOOT_FS_UUID|$(uuid ${DISKPARTITION}3)|g" -i /mnt/etc/grub.d/40_custom
sed "s|MY_ZFS_ROOT_DATASET|${ZFS_ROOT_DATASET}|g" -i /mnt/etc/grub.d/40_custom

}

boot_setup()
{

    sudo chroot /mnt apt install -y dropbear-initramfs
    sudo chroot /mnt apt remove -y dropbear-initramfs
    sudo chroot /mnt apt install -y dropbear-initramfs

    sudo mkdir -p /mnt/etc/dropbear/initramfs
    sudo cp /mnt/root/.ssh/authorized_keys /mnt/etc/dropbear/initramfs/authorized_keys
    echo "DROPBEAR_OPTIONS=\"-I 180 -j -k -p ${DROPBEAR_PORT} -s -c cryptroot-unlock\"" | sudo tee -a /mnt/etc/dropbear/initramfs/dropbear.conf

    sed 's|^GRUB_CMDLINE_LINUX_DEFAULT.*$|GRUB_CMDLINE_LINUX_DEFAULT="console=tty1 console=ttyS0,115200n8 loglevel=7 rootdelay=10"|g' -i /mnt/etc/default/grub
    echo 'GRUB_GFXMODE=640x480' >> /mnt/etc/default/grub
    sed 's|^GRUB_TIMEOUT=.*$|GRUB_TIMEOUT=10|g' -i /mnt/etc/default/grub
    sed 's|^GRUB_TIMEOUT_STYLE=.*$|GRUB_TIMEOUT_STYLE=menu|g' -i /mnt/etc/default/grub
    echo 'GRUB_DISABLE_LINUX_UUID=true' >> /mnt/etc/default/grub
    echo 'GRUB_DISABLE_OS_PROBER=true' >> /mnt/etc/default/grub

    echo 'GRUB_TERMINAL="console serial"' >> /mnt/etc/default/grub
    echo 'GRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"' >> /mnt/etc/default/grub

    custom_grub_entry

#     cat << 'EOF' | sudo tee /mnt/etc/initramfs-tools/scripts/local-bottom/close-keystore
# #!/bin/sh
# set -ex

# echo "closing keystore from early userspace'

# if [ -e /dev/mapper/luks-keystore ]; then
# 	cryptsetup close luks-keystore
# 	echo "luks-keystore closed"
# fi
# EOF

    # otherwise the mkinitramfs hook will treat the block device as if a file then mess up its path
    # sudo patch /mnt/usr/share/initramfs-tools/hooks/cryptroot initramfs-tools__hooks__cryptroot.patch

    # another quick hack; otherwise /etc/grub.d/10_linux_zfs can't properly follow the symlink for `os-release`
    # this problem only exists in the chroot environment
    # [ ! -e /mnt/etc/os-release.symlink ] || sudo rm -f /mnt/etc/os-release.symlink
    # sudo mv /mnt/etc/os-release /mnt/etc/os-release.symlink
    # sudo cp /mnt/etc/os-release.symlink /mnt/etc/os-release

    sudo chroot /mnt sh -c "grub-probe /boot && \
        update-initramfs -c -k all || true && \
        update-grub && \
        grub-install --target=x86_64-efi --efi-directory=/boot/efi \
            --bootloader-id=$GRUB_NAME --recheck --no-floppy "
    
    # if [ -e /mnt/etc/os-release.symlink ]; then 
    #     [ ! -e /mnt/etc/os-release ] || sudo rm -f /mnt/etc/os-release
    #     sudo mv /mnt/etc/os-release.symlink /mnt/etc/os-release
    # fi
}

check_boot()
{
    echo "checking /boot"
    sudo ls -ltr /mnt/boot

    echo "checking /boot/efi"
    sudo ls -ltr /mnt/boot/efi

    sudo lsinitramfs -l $(ls -t /mnt/boot/initrd*img | head -1) > /tmp/initrd.list

    echo "checking zpool ... "
    grep "/zpool$" /tmp/initrd.list

    echo "checking zfs ... "
    grep "/zfs$" /tmp/initrd.list

    echo "checking cryptsetup ... "
    grep "/cryptsetup$" /tmp/initrd.list

    echo "checking SSH ... "
    grep "/dropbear$" /tmp/initrd.list
    grep "/authorized_keys$" /tmp/initrd.list

    echo "checking crypttab"
    grep "crypttab$" /tmp/initrd.list
}

setup_user()
{
    username="$1"
    sudo chroot /mnt sh -c "useradd -m -s /bin/bash $1 && sudo usermod -aG sudo $1 && cp -r /etc/skel/. /home/$1 && chown -R $1:$1 /home/$1 && chmod 750 /home/$1 "
    echo "set password for $1"
    sudo chroot /mnt passwd $1
}

set_credentials()
{
    # echo "set LUKS unlock passphrase"
    # sudo cryptsetup luksAddKey "${DISKPARTITION}3" --key-file=/dev/mapper/luks-keystore --keyfile-size 4096 --iter-time 1000

    echo "set root password"
    sudo chroot /mnt passwd root
}

cleanup()
{
    sudo umount /mnt/run
    sudo umount /mnt/tmp
    sudo umount /mnt/boot/efi
    sudo umount /mnt/boot
    sudo umount -R /mnt/dev
    sudo umount -R /mnt/proc
    sudo umount -R /mnt/sys
    sudo zfs unmount -a
    sudo zpool export -f "$ZFS_POOL_NAME"
}

wipe_disk
partition_disk
format_disk
misc_mount
bootstrap_rootfs
chroot_setup
pkg_setup
boot_setup
check_boot
set_credentials
setup_user "${USERNAME}"
# # cleanup
