#!/bin/bash

set -e

die() {
  echo -e "$1" > /dev/stderr
  exit 1
}

[[ $EUID -eq 0 ]] || die "Run as root or using sudo."

# Check dependencies
for DEP in hwinfo \
           lsblk \
           findmnt \
           stat \
           pv \
           fuser \
           parted \
           mkfs.ext4; do
  which $DEP > /dev/null 2>&1 || die "$DEP not installed"
done

# Check if en_US.utf8 is installed. Needed to get how many sectors device have
if ! locale -a | grep -q '^en_US.utf8$'; then
  die 'en_US.utf8 not found. Please installed this locale'
fi

MAGIC_FILENAME=i_am_the_magical_booter.dummyfile
SCRIPT=$0

usage() {
  echo Usages:
  echo "$SCRIPT --write-image <so image> <target device>"
  echo "$SCRIPT --restore-partitions <target device>"
  echo "$SCRIPT --format <target device>"
  echo "$SCRIPT --backup-partitions <target device> <bkp file>"
  echo "$SCRIPT --install-deps"
}

get_device_name() {
  [ $# == 1 ] || die 'Missing parameter to get_device_name'
  local TARGET_DEVICE=$1
  echo `hwinfo --short --scsi \
    | grep $TARGET_DEVICE \
	| sed -r "s|\s*$TARGET_DEVICE\s*||"`
}

get_sector_vars() {
  [ $# == 1 ] || die 'Missing parameter to get_sector_vars'
  local TARGET_DEVICE=$1
  SECTORS_ON_DEVICE=`LANG=en_US.utf8 \
    fdisk -l $TARGET_DEVICE \
    | head -n 1 \
	| grep -o ', [0-9]* sectors' \
	| grep -o '[0-9]*'`

  # Setting third partition to have 100 Mega bytes
  # 100 Mega bytes == 100 * 1024 * 1024 == 104.857.600
  # Each sector must have 512 bytes
  # 104.857.600 / 512 = 204800
  SECTORS_FOR_THIRD_PARTITION=204800 
  SECOND_PARTITION_LAST_SECTOR=`expr $SECTORS_ON_DEVICE - $SECTORS_FOR_THIRD_PARTITION`
  THIRD_PARTITION_FIRST_SECTOR=`expr $SECOND_PARTITION_LAST_SECTOR + 1`
  THIRD_PARTITION_SECURITY_OFFSET=10
}

backup_partitions() {
  TARGET_DEVICE=$1
  TARGET_DEVICE_NAME=`get_device_name $TARGET_DEVICE`
  BKP_FILE=$2
  
  echo "Backing up [$TARGET_DEVICE ($TARGET_DEVICE_NAME)] first 2048 sectors to [$BKP_FILE]"
  dd if=$TARGET_DEVICE of=$BKP_FILE bs=2048 count=512
  sync
  echo Done
}

format() {
  TARGET_DEVICE=$1
  TARGET_DEVICE_NAME=`get_device_name $TARGET_DEVICE`
  get_sector_vars $TARGET_DEVICE

  [ "`lsblk -dno tran $TARGET_DEVICE`" == "usb" ] \
    || die "[$TARGET_DEVICE] is not an USB device."

  read -p "Formatting [$TARGET_DEVICE ($TARGET_DEVICE_NAME)]. Is that right? Confirm typing yes uppercase: " conf

  if [[ "$conf" == "YES" ]]; then
    # To create the partitions programatically (rather than manually)
    # we're going to simulate the manual input to fdisk
    # The sed script strips off all the comments so that we can
    # document what we're doing in-line with the actual commands
    # Note that a blank line (commented as "defualt" will send a empty
    # line terminated with a newline to take the fdisk default.
    sed -e 's/\s*\([-\+0-9a-zA-Z]*\).*/\1/' << EOF | fdisk $TARGET_DEVICE
      o     # clear the in memory partition table
      g     # new GPT partition table
      n     # add new partition (this partition will be used to boot images)
      1     # partition number (1 - first partition)
            # default, first partition first sector (should be 2048)
      +10G  # make first partition 10GB
      n     # add new partition (this partition will hold all images)
      2     # partition number (2 - second partition)
            # default, start immediately after preceding partition (should be 20973568)
      $SECOND_PARTITION_LAST_SECTOR # last sector (remaining but 100MB)
      n     # add new partition (device header backup)
      3     # partition number (3 - third partition)
      $THIRD_PARTITION_FIRST_SECTOR # begin right after second partition
            # default, extend third partition to the end of the device
      p     # print the in-memory partition table
      w     # write the partition table
      q     # and we're done
EOF
  sync
  mkfs.ext4 -F -F -L so_images ${TARGET_DEVICE}2
  sync

  echo
  echo "======================================================================="
  echo "==   SUCCESS ==  PRINTING PARTITION TABLE FOR $TARGET_DEVICE_NAME   ==="
  echo "======================================================================="
  echo -e '\n\n'

  fdisk -l $TARGET_DEVICE
  else
    echo "Aborting."
    exit 0
  fi

  SECOND_PARTITION_MOUNT_POINT=`mktemp -d` || die 'Could not create temp dir'
  mount ${TARGET_DEVICE}2 $SECOND_PARTITION_MOUNT_POINT
  touch ${SECOND_PARTITION_MOUNT_POINT}/${MAGIC_FILENAME}
  cp "$SCRIPT" ${SECOND_PARTITION_MOUNT_POINT}/
  sync
  umount ${SECOND_PARTITION_MOUNT_POINT}
  rmdir $SECOND_PARTITION_MOUNT_POINT

  echo "Done."
  exit 0
}

restore() {
  TARGET_DEVICE=$1
  get_sector_vars $TARGET_DEVICE

  [ "`lsblk -dno tran $TARGET_DEVICE`" == "usb" ] || die "[$TARGET_DEVICE] is not an USB device."

  TARGET_DEVICE_NAME=`get_device_name $TARGET_DEVICE`
  read -p "Restoring [$TARGET_DEVICE ($TARGET_DEVICE_NAME)] so_images. Is that right? Confirm typing yes uppercase: " conf

  if [[ "$conf" == "YES" ]]; then
    dd if=/dev/zero of=$TARGET_DEVICE bs=100M count=1 skip=0 seek=0
    dd if=$TARGET_DEVICE of=$TARGET_DEVICE \
	  ibs=512 \
	  obs=512 \
	  count=2048 \
	  skip=`expr $THIRD_PARTITION_FIRST_SECTOR + $THIRD_PARTITION_SECURITY_OFFSET` \
	  seek=0
    sync
  else
    echo "Aborting."
    exit 0
  fi

  echo "Done."
  exit 0
}

write_image() {
  [[ $# -eq 2 ]] || { usage; die "Missing arguments"; };

  IMAGE=`/usr/bin/realpath $1`
  BASENAME=`/usr/bin/basename $IMAGE`
  TARGET_DEVICE=$2
  IMAGES_MNT_DIR=`findmnt ${TARGET_DEVICE}2 | tail -n 1 | awk '{print $1}'`
  RAMDISK_MNT_DIR=/mnt/ramdisk_magicbooter
  BLOCK_SIZE=4M

  SAFE_TMP_DIR=`mktemp -d`
  mkdir -p $SAFE_TMP_DIR
  cd $SAFE_TMP_DIR

  [ "$(lsblk -dno tran $TARGET_DEVICE)" == "usb" ] || die "[$TARGET_DEVICE] is not an USB device."
  test -e $IMAGE || die "$IMAGE not found."
  test -e ${IMAGES_MNT_DIR}/${MAGIC_FILENAME} || die "Target $TARGET_DEVICE is invalid."

  TARGET_DEVICE_NAME=`get_device_name $TARGET_DEVICE`

  IMAGE_SIZE=`stat --print=%s $IMAGE`
  [[ $IMAGE_SIZE -lt 5242880000 ]] || die "Image file is too large. Cannot proceed [$IMAGE: $IMAGE_SIZE >= 5242880000]."

  #[[ "fuser $IMAGES_MNT_DIR 2>&1" != "" ]] || { fuser -vc $IMAGES_MNT_DIR; die "$IMAGES_MNT_DIR is busy. Note: you cannot run this script directly from magic thumb drive."; }
  #echo yay
  #exit 0

  echo "Writting [$IMAGE] on [$TARGET_DEVICE ($TARGET_DEVICE_NAME)]."
  read -p "Is that right? Confirm typing yes uppercase: " conf
  [[ "$conf" == "YES" ]] || die "Aborting"

  echo "Backing up [$TARGET_DEVICE ($TARGET_DEVICE_NAME)] first 2048 sectors"
  get_sector_vars $TARGET_DEVICE
  dd if=$TARGET_DEVICE of=$TARGET_DEVICE \
    ibs=512 \
    obs=512 \
    count=2048 \
    skip=0 \
    seek=`expr $THIRD_PARTITION_FIRST_SECTOR + $THIRD_PARTITION_SECURITY_OFFSET`
  sync

  echo "Creating ramdisk at [$RAMDISK_MNT_DIR]"
  mkdir $RAMDISK_MNT_DIR
  mount -t tmpfs -o size=5100m tmpfs $RAMDISK_MNT_DIR
  echo "Copying [$IMAGE] to [$RAMDISK_MNT_DIR/$BASENAME]"
  dd if="$IMAGE" bs=$BLOCK_SIZE | pv -p -t -e -r -a -T -s $IMAGE_SIZE | dd of="$RAMDISK_MNT_DIR/$BASENAME" bs=$BLOCK_SIZE
  sync

  echo "Unmounting [${TARGET_DEVICE}2 ($TARGET_DEVICE_NAME partition 2)]"
  umount ${TARGET_DEVICE}2
  echo "Syncronizing operation..."
  sync

  echo "dding [$RAMDISK_MNT_DIR/$BASENAME] to [$TARGET_DEVICE ($TARGET_DEVICE_NAME)]"
  dd if=$RAMDISK_MNT_DIR/$BASENAME bs=$BLOCK_SIZE | pv -s $IMAGE_SIZE | dd of=$TARGET_DEVICE bs=$BLOCK_SIZE
  echo "Syncronizing operation..."
  echo
  echo Sometimes the progress bar is not accurate and this syncing operation may take some time.
  echo Please wait...
  sync

  rm $RAMDISK_MNT_DIR/$BASENAME
  umount $RAMDISK_MNT_DIR
  rmdir $RAMDISK_MNT_DIR

  echo "Done"

  cd -
  rmdir $SAFE_TMP_DIR
  exit 0
}

echo "WARNING:"
echo -e "Be sure that no other process is using the device.\n
Neither your terminal should be using its directory.\n
Current directory is [`/bin/pwd`]\n"

case "$1" in
  --restore-partitions) shift; restore $@;;
  --write-image) shift; write_image $@;;
  --format) shift; format $@;;
  --backup-partitions) shift; backup_partitions $@;;
  --install-deps) shift; apt install \
                               hwinfo \
                               util-linux `# lsblk findmnt` \
                               coreutils `# stat` \
                               pv \
                               psmisc `# fuser` \
                               parted \
                               e2fsprogs `# mkfs.ext4` ;;
  *) usage; exit 0;;
esac

