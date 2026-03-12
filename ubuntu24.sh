#!/bin/bash
set -ex

export DISK=/dev/vda
export EFISIZE=512MiB
export SWAPSIZE=2GiB
export BOOTSIZE=1GiB
export KEYSTORESIZE=24MiB
export ROOTSIZE=60GiB
export HOSTNAME="testhostname"
export TMPSIZE=8g

export OSUUID=$(dd if=/dev/urandom bs=1 count=100 2>/dev/null |
    tr -dc 'a-z0-9' | cut -c-6)

sudo swapoff --all


wipe_disk() {
    which blkdiscard
    which sgdisk
    # sudo blkdiscard --verbose --force "$DISK"
    sleep 1
    sudo sgdisk --zap-all "$DISK"
}

partition_disk() {
    sudo sgdisk --zap-all "$DISK"
    sudo sgdisk -n "1:1MiB:+${EFISIZE}" -t1:EF00 $DISK   # EFI System Partition
    sudo sgdisk -n "2::+${KEYSTORESIZE}" $DISK                # keystore
    sudo sgdisk -n "3::+${SWAPSIZE}" $DISK      # swap
    sudo sgdisk -n "4::+${BOOTSIZE}" $DISK      # boot
    sudo sgdisk -n "5::+${ROOTSIZE}" $DISK                 # root
    sudo sgdisk --print "$DISK"

}

format_disk() {
    which mkdosfs || sudo apt install -y dosfstools
    sudo mkdosfs -F 32 -s 1 -n EFI "${DISK}1" <<< yes
    sudo mkfs.ext4 -L "boot" "${DISK}4" <<< yes

    sudo dd if=/dev/urandom of=$HOME/keyfile bs=4k count=1 conv=fsync
    sleep 1

    sudo cryptsetup luksFormat --type luks2 --sector-size 4096 --key-file $HOME/keyfile --iter-time 1000 "${DISK}2" <<< "YES"


    sudo cryptsetup luksFormat --type luks2 --sector-size 4096 --key-file $HOME/keyfile --iter-time 500 "${DISK}3" <<< "YES"
    sudo cryptsetup luksFormat --type luks2 --sector-size 4096 --key-file $HOME/keyfile --iter-time 500 "${DISK}5" <<< "YES"

    sudo cryptsetup open --allow-discards --key-file $HOME/keyfile "${DISK}2" luks-keystore
    sudo dd if=$HOME/keyfile of=/dev/mapper/luks-keystore bs=4k conv=notrunc,fsync
    sudo cryptsetup close luks-keystore
    sudo cryptsetup open --readonly --key-file $HOME/keyfile "${DISK}2" luks-keystore

    sudo cryptsetup open --allow-discards --key-file /dev/mapper/luks-keystore --keyfile-size 4096 "${DISK}3" luks-swap
    sudo cryptsetup open --allow-discards --key-file /dev/mapper/luks-keystore --keyfile-size 4096 "${DISK}5" luks-root

    # sudo mkfs.ext4 -L "keystore" /dev/mapper/luks-keystore
    sudo mkswap -L "swap" /dev/mapper/luks-swap
    
    sudo zpool create \
        -o ashift=14 \
        -o autotrim=on \
        -O acltype=posixacl -O xattr=sa -O dnodesize=auto \
        -O compression=lz4 \
        -O dedup=verify \
        -O normalization=formD \
        -O relatime=on -O atime=off \
        -O canmount=off -O mountpoint=/ -R /mnt \
        rpool /dev/mapper/luks-root

    sudo zfs create -o mountpoint=/ \
        -o com.ubuntu.zsys:bootfs=yes \
        -o com.ubuntu.zsys:last-used=$(date +%s) rpool/ROOT_$OSUUID

    sudo zfs create -o com.ubuntu.zsys:bootfs=no \
        rpool/ROOT_$OSUUID/home
    
    sudo zfs create -o com.ubuntu.zsys:bootfs=no \
        rpool/ROOT_$OSUUID/var
    
    sudo zfs create -o com.ubuntu.zsys:bootfs=no \
        rpool/ROOT_$OSUUID/var/lib
    sudo zfs create rpool/ROOT_$OSUUID/var/lib/libvirt
    sudo zfs create rpool/ROOT_$OSUUID/var/lib/docker
    
    sudo zfs create -o com.ubuntu.zsys:bootfs=no \
        rpool/ROOT_$OSUUID/opt
    
    sudo zfs create -o com.ubuntu.zsys:bootfs=no \
        rpool/ROOT_$OSUUID/usr

    sudo cryptsetup luksAddKey "${DISK}2" --key-file=/dev/mapper/luks-keystore --keyfile-size 4096 --iter-time 1000
}

uuid()
{
    [ -b "$1" ] && sudo blkid -o value --match-tag UUID "$1"
}

misc_mount()
{
    sudo mkdir -p /mnt/boot /mnt/root
    sudo mount "${DISK}4" /mnt/boot

    sudo mkdir -p /mnt/boot/efi
    sudo mount "${DISK}1" /mnt/boot/efi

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
    which mirrorselect >> /dev/null || sudo snap install mirrorselect
    mirrorselect --max 10 --country US 2>/dev/null | awk '{print $4}' | head -1
}

bootstrap_rootfs()
{
    which debootstrap || sudo apt install -y debootstrap
    sudo debootstrap noble /mnt $(fastest_mirror)
}

fstab_setup()
{
    echo "UUID=$(uuid ${DISK}4) /boot ext4 defaults,noatime,discard 0 0"
    echo "UUID=$(uuid ${DISK}1) /boot/efi vfat defaults,umask=0077 0 0"
    echo "UUID=$(uuid /dev/mapper/luks-swap) none swap defaults 0 0"
    echo "tmpfs /tmp tmpfs rw,nodev,nosuid,size=${TMPSIZE} 0 0"
}

crypttab_setup()
{
    echo "luks-keystore UUID=$(uuid ${DISK}2) none                      luks,discard,readonly,initramfs,tries=0"
    echo "luks-swap     UUID=$(uuid ${DISK}3) /dev/mapper/luks-keystore luks,discard,keyfile-size=4096,initramfs"
    echo "luks-root     UUID=$(uuid ${DISK}5) /dev/mapper/luks-keystore luks,discard,keyfile-size=4096,initramfs"
}

chroot_setup()
{
    if [ -e /etc/zfs/zpool.cache ]; then
        sudo mkdir -p /mnt/etc/zfs
        sudo cp /etc/zfs/zpool.cache /mnt/etc/zfs/
    fi

    sudo hostname "$HOSTNAME"
    hostname | sudo tee /mnt/etc/hostname

    printf "\n127.0.1.1       $HOSTNAME\n" | sudo tee -a /mnt/etc/hosts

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
    sudo chroot /mnt sh -c "apt update && apt install -y \
        grub-efi-amd64 grub-efi-amd64-signed linux-image-generic shim-signed \
        cryptsetup zfsutils-linux \
        cryptsetup-initramfs dropbear-initramfs initramfs-tools zfs-initramfs tpm2-initramfs-tool \
        vim less tmux sudo wget curl coreutils grep sed moreutils"
}

boot_setup()
{
    sudo chroot /mnt sh -c "grub-probe /boot && \
        update-initramfs -c -k all || true && \
        update-grub && \
        grub-install --target=x86_64-efi --efi-directory=/boot/efi \
            --bootloader-id=ubuntu --recheck --no-floppy "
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
}

setup_root()
{
    echo "setting up root password"
    sudo chroot /mnt passwd root
}

# wipe_disk
# partition_disk
# format_disk
# misc_mount
# bootstrap_rootfs
# chroot_setup
# pkg_setup
# boot_setup
# check_boot
setup_root