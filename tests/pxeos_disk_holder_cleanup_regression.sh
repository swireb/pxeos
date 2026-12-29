#!/usr/bin/env bash
# Mock-only regression for disabling unsolicited MD auto-assembly, releasing
# exclusive target-disk block holders before partitioning, and attaching active
# holder snapshots to PARTPROBE_FAILED diagnostics. Never touches real disks.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
overlay="$root/Buildroot/board/PXEOS/PXEOS/rootfs_overlay"
funcs="$overlay/usr/share/pxeos/lib/funcs.sh"
download="$overlay/bin/pxeos.download"
s99="$overlay/etc/init.d/S99pxeos"
udev_rule="$overlay/etc/udev/rules.d/64-md-raid-assembly.rules"

tmp=$(mktemp -d /tmp/pxeos-disk-holder.XXXXXX)
case "$tmp" in /tmp/pxeos-disk-holder.*) ;; *) exit 2 ;; esac
trap 'rm -rf -- "$tmp"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# 1. Static contracts
[[ -f $udev_rule ]] || fail 'missing 64-md-raid-assembly.rules override'
if grep -vE '^[[:space:]]*(#|$)' "$udev_rule" | grep -q .; then
    fail '64-md-raid-assembly.rules override must be comment-only'
fi
grep -Fq 'if [[ $mdraid == true ]]; then' "$s99" || fail 'S99pxeos lost explicit mdraid=true guard'
grep -Fq 'mdadm --assemble --scan' "$s99" || fail 'S99pxeos lost explicit mdadm assemble'

for cfg in kernelx64.config kernelx86.config kernelarm64.config; do
    cfg_path="$root/configs/$cfg"
    grep -Fxq '# CONFIG_MD_AUTODETECT is not set' "$cfg_path" || fail "$cfg must disable CONFIG_MD_AUTODETECT"
    ! grep -Fxq 'CONFIG_MD_AUTODETECT=y' "$cfg_path" || fail "$cfg still enables CONFIG_MD_AUTODETECT"
    grep -Fxq 'CONFIG_MD=y' "$cfg_path" || fail "$cfg must keep CONFIG_MD=y"
    grep -Fxq 'CONFIG_BLK_DEV_MD=y' "$cfg_path" || fail "$cfg must keep CONFIG_BLK_DEV_MD=y"
    grep -Fxq '# CONFIG_SCSI_SCAN_ASYNC is not set' "$cfg_path" || fail "$cfg must disable CONFIG_SCSI_SCAN_ASYNC"
    ! grep -Fxq 'CONFIG_SCSI_SCAN_ASYNC=y' "$cfg_path" || fail "$cfg still enables CONFIG_SCSI_SCAN_ASYNC"
done

lvm_line=$(grep -n 'rootpxe_lvm_deactivate_target_disk_vgs "\$hd"' "$download" | head -n1 | cut -d: -f1)
holder_mpa_line=$(grep -n 'rootpxe_release_target_disk_holders \$disks' "$download" | head -n1 | cut -d: -f1)
holder_single_line=$(grep -n 'rootpxe_release_target_disk_holders "\$hd"' "$download" | head -n1 | cut -d: -f1)
prepare_line=$(grep -nF '|| preparePartitions' "$download" | head -n1 | cut -d: -f1)
post_validate_line=$(grep -n 'rootpxe_validate_deployment_layout "\$hd" "\$originalSchemaFile"' "$download" | tail -n1 | cut -d: -f1)
wipe_line=$(grep -n 'rootpxe_wipe_target_disk_signatures "\$hd"' "$download" | head -n1 | cut -d: -f1)
apply_line=$(grep -n 'rootpxe_apply_deployment_layout "\$hd" "\$sector_metadata"' "$download" | head -n1 | cut -d: -f1)
[[ $lvm_line =~ ^[1-9][0-9]*$ && $holder_mpa_line =~ ^[1-9][0-9]*$ && $holder_single_line =~ ^[1-9][0-9]*$ && $prepare_line =~ ^[1-9][0-9]*$ && $post_validate_line =~ ^[1-9][0-9]*$ && $wipe_line =~ ^[1-9][0-9]*$ && $apply_line =~ ^[1-9][0-9]*$ ]] || fail 'missing expected lines in pxeos.download'
(( holder_mpa_line < prepare_line && lvm_line < holder_single_line && holder_single_line < prepare_line )) || fail 'pxeos.download holder release order is wrong'
(( post_validate_line < wipe_line && wipe_line < apply_line )) || fail 'pxeos.download signature wipe order is wrong'

# Load real helper functions from funcs.sh
for helper in rootpxe_target_disk_sysfs_name rootpxe_target_disk_sysfs_nodes rootpxe_target_disk_holder_snapshot rootpxe_release_target_disk_holders rootpxe_wipe_target_disk_signatures; do
    eval "$(sed -n "/^${helper}() {/,/^}/p" "$funcs")"
done

mk_node() {
    local root_dir="$1" name="$2"
    mkdir -p "$root_dir/class/block/$name/holders" "$root_dir/class/block/$name/slaves"
}

mk_part() {
    local root_dir="$1" parent="$2" part="$3"
    mk_node "$root_dir" "$part"
    mkdir -p "$root_dir/class/block/$parent/$part"
    : >"$root_dir/class/block/$parent/$part/partition"
    : >"$root_dir/class/block/$part/partition"
}

link_edge() {
    local root_dir="$1" slave="$2" holder="$3"
    ln -s "../../$holder" "$root_dir/class/block/$slave/holders/$holder"
    ln -s "../../$slave" "$root_dir/class/block/$holder/slaves/$slave"
}

remove_node() {
    local root_dir="$1" name="$2"
    local entry sname
    for entry in "$root_dir/class/block/$name/slaves"/*; do
        [[ -e $entry || -L $entry ]] || continue
        sname="${entry##*/}"
        rm -f "$root_dir/class/block/$sname/holders/$name"
    done
    rm -rf "$root_dir/class/block/$name"
    for p in "$root_dir/class/block"/*/"$name"; do
        [[ -d $p ]] && rm -rf "$p" || true
    done
    return 0
}

# 2. Single-disk MD holder (sda1 -> md127)
sys="$tmp/case2"; mk_node "$sys" sda; mk_part "$sys" sda sda1; mk_node "$sys" md127; : >"$sys/class/block/md127/md"
link_edge "$sys" sda1 md127
trace="$tmp/case2.trace"; : >"$trace"
(
    ROOTPXE_SYSFS_ROOT="$sys"
    rootpxe_run_logged_mutation() { local _l="$1" _t="$2"; shift 2; "$@"; }
    mdadm() {
        printf 'mdadm:%s\n' "$*" >>"$trace"
        [[ $1 == --stop && $2 == /dev/md127 ]] && remove_node "$sys" md127
    }
    udevadm() { printf 'udevadm:%s\n' "$*" >>"$trace"; }
    rootpxe_release_target_disk_holders /dev/sda || fail 'case2 release failed'
)
grep -Fxq 'mdadm:--stop /dev/md127' "$trace" || fail 'case2 did not stop /dev/md127'
grep -Fq 'udevadm:settle' "$trace" || fail 'case2 did not settle udev'

# 3. Nested IMSM/MD/partition/DM stack (sda -> md126 -> md127 -> md127p1 -> dm-0)
sys="$tmp/case3"
mk_node "$sys" sda
mk_node "$sys" md126; : >"$sys/class/block/md126/md"
mk_node "$sys" md127; : >"$sys/class/block/md127/md"
mk_part "$sys" md127 md127p1
mk_node "$sys" dm-0; mkdir -p "$sys/class/block/dm-0/dm"; printf 'vg_old-lv_root\n' >"$sys/class/block/dm-0/dm/name"
link_edge "$sys" sda md126
link_edge "$sys" md126 md127
link_edge "$sys" md127p1 dm-0
trace="$tmp/case3.trace"; : >"$trace"
(
    ROOTPXE_SYSFS_ROOT="$sys"
    rootpxe_run_logged_mutation() { local _l="$1" _t="$2"; shift 2; "$@"; }
    dmsetup() {
        printf 'dmsetup:%s\n' "$*" >>"$trace"
        [[ $1 == remove && $2 == vg_old-lv_root ]] && remove_node "$sys" dm-0
    }
    mdadm() {
        printf 'mdadm:%s\n' "$*" >>"$trace"
        if [[ $1 == --stop && $2 == /dev/md127 ]]; then
            remove_node "$sys" md127p1
            remove_node "$sys" md127
        elif [[ $1 == --stop && $2 == /dev/md126 ]]; then
            remove_node "$sys" md126
        fi
    }
    udevadm() { printf 'udevadm:%s\n' "$*" >>"$trace"; }
    rootpxe_release_target_disk_holders /dev/sda || fail 'case3 nested release failed'
)
dm_ln=$(grep -nFx 'dmsetup:remove vg_old-lv_root' "$trace" | cut -d: -f1)
md127_ln=$(grep -nFx 'mdadm:--stop /dev/md127' "$trace" | cut -d: -f1)
md126_ln=$(grep -nFx 'mdadm:--stop /dev/md126' "$trace" | cut -d: -f1)
[[ $dm_ln -lt $md127_ln && $md127_ln -lt $md126_ln ]] || { cat "$trace" >&2; fail 'case3 teardown order wrong'; }

# 4. Cross-disk holder (sda1 + sdb1 -> md0) targeting only /dev/sda must still reclaim md0
sys="$tmp/case4"
mk_node "$sys" sda; mk_part "$sys" sda sda1
mk_node "$sys" sdb; mk_part "$sys" sdb sdb1
mk_node "$sys" md0; : >"$sys/class/block/md0/md"
link_edge "$sys" sda1 md0
link_edge "$sys" sdb1 md0
trace="$tmp/case4.trace"; : >"$trace"
(
    ROOTPXE_SYSFS_ROOT="$sys"
    rootpxe_run_logged_mutation() { local _l="$1" _t="$2"; shift 2; "$@"; }
    mdadm() {
        printf 'mdadm:%s\n' "$*" >>"$trace"
        [[ $1 == --stop && $2 == /dev/md0 ]] && remove_node "$sys" md0
    }
    udevadm() { printf 'udevadm:%s\n' "$*" >>"$trace"; }
    rootpxe_release_target_disk_holders /dev/sda || fail 'case4 must reclaim cross-disk holder on permitted target'
)
grep -Fxq 'mdadm:--stop /dev/md0' "$trace" || fail 'case4 did not stop /dev/md0'
grep -Fq 'udevadm:settle' "$trace" || fail 'case4 did not settle udev'

# 5. Multi-disk mpa (sda1 + sdb1 -> md0) targeting both /dev/sda and /dev/sdb
sys="$tmp/case5"
mk_node "$sys" sda; mk_part "$sys" sda sda1
mk_node "$sys" sdb; mk_part "$sys" sdb sdb1
mk_node "$sys" md0; : >"$sys/class/block/md0/md"
link_edge "$sys" sda1 md0
link_edge "$sys" sdb1 md0
trace="$tmp/case5.trace"; : >"$trace"
(
    ROOTPXE_SYSFS_ROOT="$sys"
    rootpxe_run_logged_mutation() { local _l="$1" _t="$2"; shift 2; "$@"; }
    mdadm() {
        printf 'mdadm:%s\n' "$*" >>"$trace"
        [[ $1 == --stop && $2 == /dev/md0 ]] && remove_node "$sys" md0
    }
    udevadm() { printf 'udevadm:%s\n' "$*" >>"$trace"; }
    rootpxe_release_target_disk_holders /dev/sda /dev/sdb || fail 'case5 mpa release failed'
)
grep -Fxq 'mdadm:--stop /dev/md0' "$trace" || fail 'case5 did not stop /dev/md0'

# 6. Deploying to /dev/md0 itself (dm-0 on md0p1) must remove dm-0 and never stop md0
sys="$tmp/case6"
mk_node "$sys" sda
mk_node "$sys" sdb
mk_node "$sys" md0; : >"$sys/class/block/md0/md"
mk_part "$sys" md0 md0p1
mk_node "$sys" dm-0; mkdir -p "$sys/class/block/dm-0/dm"; printf 'md_vg-root\n' >"$sys/class/block/dm-0/dm/name"
link_edge "$sys" sda md0
link_edge "$sys" sdb md0
link_edge "$sys" md0p1 dm-0
trace="$tmp/case6.trace"; : >"$trace"
(
    ROOTPXE_SYSFS_ROOT="$sys"
    rootpxe_run_logged_mutation() { local _l="$1" _t="$2"; shift 2; "$@"; }
    dmsetup() {
        printf 'dmsetup:%s\n' "$*" >>"$trace"
        [[ $1 == remove && $2 == md_vg-root ]] && remove_node "$sys" dm-0
    }
    mdadm() { printf 'mdadm:%s\n' "$*" >>"$trace"; }
    udevadm() { printf 'udevadm:%s\n' "$*" >>"$trace"; }
    rootpxe_release_target_disk_holders /dev/md0 || fail 'case6 md0 target release failed'
)
grep -Fxq 'dmsetup:remove md_vg-root' "$trace" || fail 'case6 did not remove dm-0'
! grep -Fq 'mdadm:--stop /dev/md0' "$trace" || fail 'case6 must never stop target /dev/md0'

# 7. Failed mdadm --stop reports holder_release_failed and remaining holder
sys="$tmp/case7"; mk_node "$sys" sda; mk_part "$sys" sda sda1; mk_node "$sys" md127; : >"$sys/class/block/md127/md"
link_edge "$sys" sda1 md127
(
    ROOTPXE_SYSFS_ROOT="$sys"
    rootpxe_run_logged_mutation() { local _l="$1" _t="$2"; shift 2; "$@"; }
    mdadm() { return 1; }
    udevadm() { :; }
    if rootpxe_release_target_disk_holders /dev/sda; then
        fail 'case7 must fail when mdadm --stop fails'
    fi
    [[ $rootpxe_target_holder_reason == holder_release_failed ]] || fail "case7 wrong reason: $rootpxe_target_holder_reason"
    [[ $rootpxe_target_holders_remaining == md127 ]] || fail "case7 wrong remaining: $rootpxe_target_holders_remaining"
)

# 8. rootpxe_apply_deployment_layout appends active holders to partition-reread.log on PARTPROBE_FAILED
sys="$tmp/case8"; mk_node "$sys" sda; mk_part "$sys" sda sda1; mk_node "$sys" md127; : >"$sys/class/block/md127/md"
link_edge "$sys" sda1 md127
pub_log="$tmp/case8-partition-reread.log"
template="$tmp/case8.partitions"
plan="$tmp/case8.plan.json"
cat >"$template" <<'EOF'
label: gpt
device: /dev/sda
unit: sectors
first-lba: 2048
last-lba: 99999
sector-size: 512

/dev/sda1 : start=        2048, size=       40960, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
EOF
printf '[{"number":1,"startSectors":2048,"resolvedSectors":40960}]\n' >"$plan"
for fn in rootpxe_gpt_backup_sectors rootpxe_validate_partition_lba_contract rootpxe_cleanup_deployment_partition_file rootpxe_layout_apply_failed rootpxe_apply_deployment_layout; do
    eval "$(sed -n "/^${fn}() {/,/^}/p" "$funcs")"
done
(
    ROOTPXE_SYSFS_ROOT="$sys"
    rootpxe_resolved_layout_file="$plan"
    rootpxe_deployment_layout_changed=no
    rootpxe_lvm_json_jq() { command jq "$@"; }
    rootpxe_require_unused_target_disks() { :; }
    rootpxe_task_console_failure() { :; }
    rootpxe_stage() { :; }
    rootpxe_log_raw_file() { rootpxe_log_raw_path=$(mktemp "$tmp/raw.XXXXXX"); }
    rootpxe_log_publish() {
        local name="$1" src="$2"
        [[ $name == partition-reread.log ]] && cp -- "$src" "$pub_log"
        return 0
    }
    flock() { shift; "$@"; }
    sfdisk() { return 0; }
    udevadm() { return 0; }
    sleep() { return 0; }
    blockdev() {
        case "$1" in
            --getss) printf '512\n' ;;
            --getsize64) printf '51200000\n' ;;
            --rereadpt) printf 'blockdev: ioctl error on BLKRRPART: Device or resource busy\n' >&2; return 1 ;;
            *) return 1 ;;
        esac
    }
    if rootpxe_apply_deployment_layout /dev/sda "$template"; then
        fail 'case8 must fail on BLKRRPART error'
    fi
    [[ $rootpxe_layout_apply_code == PARTPROBE_FAILED ]] || fail "case8 wrong code: $rootpxe_layout_apply_code"
    [[ $rootpxe_layout_apply_reason == partition_table_reread_failed ]] || fail "case8 wrong reason: $rootpxe_layout_apply_reason"
    [[ $rootpxe_layout_diagnostics_file == /tmp/log/partition-reread.log ]] || fail "case8 wrong diag file: $rootpxe_layout_diagnostics_file"
)
grep -Fq 'active holders on /dev/sda:' "$pub_log" || { cat "$pub_log" >&2; fail 'case8 missing active holders header'; }
grep -Fq 'md127' "$pub_log" || { cat "$pub_log" >&2; fail 'case8 missing md127 in diagnostic log'; }

# 9. rootpxe_wipe_target_disk_signatures wipes partition and whole disk signatures
sys="$tmp/case9"; mk_node "$sys" sda; mk_part "$sys" sda sda1
trace="$tmp/case9.trace"; : >"$trace"
(
    ROOTPXE_SYSFS_ROOT="$sys"
    ROOTPXE_DEV_ROOT="$tmp/case9-dev"
    mkdir -p "$ROOTPXE_DEV_ROOT"
    mdadm() { printf 'mdadm:%s\n' "$*" >>"$trace"; }
    wipefs() { printf 'wipefs:%s\n' "$*" >>"$trace"; }
    udevadm() { printf 'udevadm:%s\n' "$*" >>"$trace"; }
    rootpxe_wipe_target_disk_signatures /dev/sda || fail 'case9 wipe failed'
)
grep -Fxq "mdadm:--zero-superblock --force $tmp/case9-dev/sda1" "$trace" || { cat "$trace" >&2; fail 'case9 missing partition mdadm zero'; }
grep -Fxq "wipefs:-a $tmp/case9-dev/sda1" "$trace" || { cat "$trace" >&2; fail 'case9 missing partition wipefs'; }
grep -Fxq 'mdadm:--zero-superblock --force /dev/sda' "$trace" || { cat "$trace" >&2; fail 'case9 missing disk mdadm zero'; }
grep -Fxq 'wipefs:-a /dev/sda' "$trace" || { cat "$trace" >&2; fail 'case9 missing disk wipefs'; }
grep -Fq 'udevadm:settle' "$trace" || { cat "$trace" >&2; fail 'case9 missing udevadm settle'; }

# 10. rootpxe_select_hard_disks filters virtual/floppy/boot/zero-size devices and honors mdraid=true
eval "$(sed -n '/^rootpxe_select_hard_disks() {/,/^}/p' "$funcs")"
(
    lsblk() {
        printf '/dev/md0 100G\n/dev/dm-0 100G\n/dev/sr0 4G\n/dev/fd0 1.4M\n/dev/mmcblk0boot0 4M\n/dev/sdb 0B\n/dev/sdq 200G\n/dev/vda 80G\n'
    }
    handleError() { printf 'ERR:%s\n' "$*" >&2; return 1; }
    imgType=n; type=down; fdrive=''; largesize=''
    mdraid=false
    rootpxe_select_hard_disks
    [[ $hd == /dev/sdq && $disks == /dev/sdq ]] || fail "case10 mdraid=false got hd=$hd disks=$disks"
    imgType=mpa; type=up
    rootpxe_select_hard_disks
    [[ $disks == '/dev/sdq /dev/vda' ]] || fail "case10 mpa mdraid=false got disks=$disks"
    mdraid=true
    rootpxe_select_hard_disks
    [[ $disks == '/dev/md0 /dev/sdq /dev/vda' ]] || fail "case10 mpa mdraid=true got disks=$disks"
)

# 11. disk-health.sh retries transient empty enumeration, excludes floppy, and never turns errors into NO_DISKS_DETECTED
disk_health_lib="$overlay/usr/share/pxeos/lib/disk-health.sh"
mkdir -p "$tmp/case11-bin"
cat >"$tmp/case11-bin/timeout" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == -k ]] && shift 2
shift
"$@"
EOF
cat >"$tmp/case11-bin/smartctl" <<'EOF'
#!/usr/bin/env bash
printf '{"smart_status":{"passed":true}}\n'
EOF
cat >"$tmp/case11-bin/udevadm" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$tmp/case11-bin/lsblk" <<'EOF'
#!/usr/bin/env bash
n=$(<"$CASE11_CALLS"); n=$((n + 1)); printf '%s\n' "$n" >"$CASE11_CALLS"
case "$CASE11_MODE" in
    recover)
        if (( n == 1 )); then
            printf '{"blockdevices":[{"path":"/dev/fd0","type":"disk","size":1474560}]}\n'
        else
            printf '{"blockdevices":[{"path":"/dev/sda","type":"disk","tran":"sata","size":1000}]}\n'
        fi
        ;;
    floppy_only)
        printf '{"blockdevices":[{"path":"/dev/fd0","type":"disk","size":1474560}]}\n'
        ;;
    error_on_second)
        if (( n == 1 )); then
            printf '{"blockdevices":[]}\n'
        else
            exit 1
        fi
        ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$tmp/case11-bin"/*

# 11a: empty on attempt 1, /dev/sda on attempt 2 -> returns 0, uploads /dev/sda, never []
(
    . "$disk_health_lib"
    PATH="$tmp/case11-bin:$PATH"
    calls="$tmp/case11a.calls"; printf '0\n' >"$calls"
    uploads="$tmp/case11a.uploads"; : >"$uploads"
    export CASE11_CALLS="$calls" CASE11_MODE=recover
    rootpxe_require_task_context() { return 0; }
    rootpxe_task_curl() { printf '%s\n' "$@" >>"$uploads"; printf '{"success":true}\n'; }
    taskType=deploy taskid=1 task_token=tok mac=00:11:22:33:44:55 rootpxe_api=http://fixture/
    ROOTPXE_NO_DISK_RECHECK_ATTEMPTS=3 ROOTPXE_NO_DISK_RECHECK_DELAY=0 rootpxe_send_disk_health || fail 'case11a should recover on attempt 2'
    [[ $(<"$calls") == 2 ]] || fail "case11a wrong call count: $(<"$calls")"
    grep -Fq '"device":"/dev/sda"' "$uploads" || fail 'case11a did not upload /dev/sda'
    ! grep -Fq '"disks":[]' "$uploads" || fail 'case11a uploaded empty disks array'
)

# 11b: only /dev/fd0 across all attempts -> returns 2, uploads [] once
(
    . "$disk_health_lib"
    PATH="$tmp/case11-bin:$PATH"
    calls="$tmp/case11b.calls"; printf '0\n' >"$calls"
    uploads="$tmp/case11b.uploads"; : >"$uploads"
    export CASE11_CALLS="$calls" CASE11_MODE=floppy_only
    rootpxe_require_task_context() { return 0; }
    rootpxe_task_curl() { printf '%s\n' "$@" >>"$uploads"; printf '{"success":true}\n'; }
    taskType=deploy taskid=1 task_token=tok mac=00:11:22:33:44:55 rootpxe_api=http://fixture/
    rc=0
    ROOTPXE_NO_DISK_RECHECK_ATTEMPTS=3 ROOTPXE_NO_DISK_RECHECK_DELAY=0 rootpxe_send_disk_health || rc=$?
    [[ $rc -eq 2 ]] || fail "case11b expected rc=2 got $rc"
    [[ $(<"$calls") == 3 ]] || fail "case11b expected 3 attempts got $(<"$calls")"
    [[ $(grep -c '"disks":\[\]' "$uploads") -eq 1 ]] || fail 'case11b must upload empty array once'
)

# 11c: empty on attempt 1, lsblk failure on attempt 2 -> returns 1 (NOT 2), no upload
(
    . "$disk_health_lib"
    PATH="$tmp/case11-bin:$PATH"
    calls="$tmp/case11c.calls"; printf '0\n' >"$calls"
    uploads="$tmp/case11c.uploads"; : >"$uploads"
    export CASE11_CALLS="$calls" CASE11_MODE=error_on_second
    rootpxe_require_task_context() { return 0; }
    rootpxe_task_curl() { printf '%s\n' "$@" >>"$uploads"; printf '{"success":true}\n'; }
    taskType=deploy taskid=1 task_token=tok mac=00:11:22:33:44:55 rootpxe_api=http://fixture/
    rc=0
    ROOTPXE_NO_DISK_RECHECK_ATTEMPTS=3 ROOTPXE_NO_DISK_RECHECK_DELAY=0 rootpxe_send_disk_health || rc=$?
    [[ $rc -eq 1 ]] || fail "case11c expected rc=1 got $rc"
    [[ ! -s $uploads ]] || fail 'case11c must not upload empty report on lsblk failure'
)

# 12. pxeos-storage-probe waits for delayed async disk appearance when a PCI storage controller exists
probe_src="$overlay/bin/pxeos-storage-probe"
ptmp="$tmp/case12"
mkdir -p "$ptmp"/{mock,run,lib/modules/test-kernel,etc,sys/bus/pci/devices/a,sys/class/block,sys/devices/pci/block}
printf 'test-kernel\n' >"$ptmp/etc/pxeos-storage-kernel"
printf 'test:a\n' >"$ptmp/sys/bus/pci/devices/a/modalias"
printf '0x010601\n' >"$ptmp/sys/bus/pci/devices/a/class"
ln -s /storage-driver "$ptmp/sys/bus/pci/devices/a/driver"
printf 'ahci\nlibata\n' >"$ptmp/lib/modules/test-kernel/pxeos-storage.modules"
touch "$ptmp/lib/modules/test-kernel/modules.dep.bin" "$ptmp/lib/modules/test-kernel/modules.alias.bin"
sed -e "s|/run/pxeos-storage|$ptmp/run/pxeos-storage|g" \
    -e "s|/etc/pxeos-storage-kernel|$ptmp/etc/pxeos-storage-kernel|g" \
    -e "s|/lib/modules|$ptmp/lib/modules|g" \
    -e "s|/sys/bus|$ptmp/sys/bus|g" \
    -e "s|/sys/class/block|$ptmp/sys/class/block|g" \
    -e 's|^wait_seconds=30$|wait_seconds=5|' "$probe_src" >"$ptmp/pxeos-storage-probe"
chmod +x "$ptmp/pxeos-storage-probe"
cat >"$ptmp/mock/uname" <<'MOCK'
#!/usr/bin/env bash
printf 'test-kernel\n'
MOCK
cat >"$ptmp/mock/modprobe" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
    '-R test:a') printf 'ahci\n' ;;
    libata|ahci) exit 0 ;;
    *) exit 1 ;;
esac
MOCK
cat >"$ptmp/mock/udevadm" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
cat >"$ptmp/mock/dmesg" <<'MOCK'
#!/usr/bin/env bash
printf 'ahci 0000:00:17.0: version 3.0\n'
MOCK
chmod +x "$ptmp/mock"/*
(
    sleep 0.3
    mkdir -p "$ptmp/sys/devices/pci/block/sda"
    printf '8:0\n' >"$ptmp/sys/devices/pci/block/sda/dev"
    printf '1000\n' >"$ptmp/sys/devices/pci/block/sda/size"
    printf '1\n' >"$ptmp/sys/devices/pci/block/sda/diskseq"
    ln -s "$ptmp/sys/devices/pci/block/sda" "$ptmp/sys/class/block/sda"
) &
creator_pid=$!
PATH="$ptmp/mock:$PATH" PXEOS_STORAGE_DISK_SETTLE_SECONDS=3 PXEOS_STORAGE_POLL_INTERVAL=0.1 "$ptmp/pxeos-storage-probe" start
PATH="$ptmp/mock:$PATH" PXEOS_STORAGE_DISK_SETTLE_SECONDS=3 PXEOS_STORAGE_POLL_INTERVAL=0.1 "$ptmp/pxeos-storage-probe" wait || { wait "$creator_pid" || true; fail 'case12 probe failed to wait for delayed disk'; }
wait "$creator_pid" || true
grep -Fq '/sda' "$ptmp/run/pxeos-storage/disks" || { cat "$ptmp/run/pxeos-storage/disks" >&2; fail 'case12 missing delayed sda in snapshot'; }
PATH="$ptmp/mock:$PATH" "$ptmp/pxeos-storage-probe" check || fail 'case12 check failed after delayed disk appeared'

printf 'PASS: PXEOS disk holder cleanup regression\n'
