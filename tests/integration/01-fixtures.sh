#!/bin/bash
# Create deterministic test guests: 2-disk QEMU VM (cirros) and unprivileged LXC (alpine)
# with an extra mount point. Records baseline checksums/metadata in $FIX.
. "$(dirname "$0")/lib.sh"

CIRROS=/var/lib/vz/fixtures/cirros.img
TEMPLATE=$(pveam list local | awk '/alpine-.*amd64/{print $1}' | tail -1)
STORE=${GUEST_STORE:-local-lvm}

log "creating VM $VM_SRC"
destroy_guest $VM_SRC
qm create $VM_SRC --name spike-vm --memory 256 --cores 1 --scsihw virtio-scsi-pci \
  --serial0 socket --vga serial0 --ostype l26 --net0 virtio,bridge=vmbr0 >/dev/null
qm set $VM_SRC --scsi0 "$STORE:0,import-from=$CIRROS" >/dev/null
qm set $VM_SRC --scsi1 "$STORE:1" --boot order=scsi0 >/dev/null
qm config $VM_SRC | grep -q '^smbios1:.*uuid=' || { echo "no smbios1 uuid" >&2; exit 1; }

# deterministic data on the second disk: 32 MiB pseudo-random at 0, marker at 512 MiB
DATA=$(pvesm path "$(qm config $VM_SRC | awk -F'[ ,]' '$1=="scsi1:"{print $2}')")
openssl enc -aes-128-ctr -nosalt -pass pass:pve-restic-fixture -pbkdf2 -in <(head -c $((32*1024*1024)) /dev/zero) \
  2>/dev/null | dd of="$DATA" bs=1M conv=fsync status=none
printf 'pve-restic fixture marker %s\n' "$VM_SRC" | dd of="$DATA" bs=1M seek=512 conv=notrunc,fsync status=none
vm_disk_sum $VM_SRC scsi0 > "$FIX/vm-scsi0.sha256"
vm_disk_sum $VM_SRC scsi1 > "$FIX/vm-scsi1.sha256"
log "VM disks: scsi0 $(cat "$FIX/vm-scsi0.sha256") scsi1 $(cat "$FIX/vm-scsi1.sha256")"

log "creating CT $CT_SRC from $TEMPLATE"
destroy_guest $CT_SRC
pct create $CT_SRC "$TEMPLATE" --hostname spike-ct --unprivileged 1 --memory 128 --swap 0 \
  --rootfs "$STORE:1" --mp0 "$STORE:1,mp=/data,backup=1" --net0 name=eth0,bridge=vmbr0,ip=manual >/dev/null

pct mount $CT_SRC >/dev/null
R=/var/lib/lxc/$CT_SRC/rootfs
B=100000
mkdir -p $R/fixture/dir $R/data/fixture
head -c 3000000 /dev/zero | openssl enc -aes-128-ctr -nosalt -pass pass:ct -pbkdf2 2>/dev/null > $R/fixture/random.bin
echo "hello from pve-restic" > $R/fixture/hello.txt
echo "owned by 1000" > $R/fixture/user-file
echo "secret" > $R/fixture/mode600
cp $R/fixture/hello.txt $R/fixture/setuid-file
echo "linked" > $R/fixture/hardlink-a; ln $R/fixture/hardlink-a $R/fixture/hardlink-b
ln -s hello.txt $R/fixture/symlink
mkfifo $R/fixture/fifo
truncate -s 50M $R/fixture/sparse.img; echo tail | dd of=$R/fixture/sparse.img bs=1 seek=$((40*1024*1024)) conv=notrunc status=none
echo "on mount point" > $R/data/fixture/mp-file
head -c 1000000 /dev/zero | openssl enc -aes-128-ctr -nosalt -pass pass:mp -pbkdf2 2>/dev/null > $R/data/fixture/mp-random.bin
chown -R $B:$B $R/fixture $R/data/fixture
chown $((B+1000)):$((B+1000)) $R/fixture/user-file $R/fixture/dir
chown $((B+33)):$((B+44)) $R/data/fixture/mp-file
chmod 600 $R/fixture/mode600; chmod 4755 $R/fixture/setuid-file; chmod 1777 $R/fixture/dir
setfattr -n user.pverestic -v fixture-xattr $R/fixture/hello.txt
setfacl -m u:$((B+1000)):rw $R/fixture/hello.txt
pct unmount $CT_SRC >/dev/null
ct_manifest $CT_SRC "$FIX/ct"
log "CT fixture files: $(wc -l < "$FIX/ct.meta") entries"
record fixtures PASS "vm=$VM_SRC ct=$CT_SRC"
