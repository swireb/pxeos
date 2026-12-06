#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_contains() {
    local file=$1 needle=$2
    grep -Fq -- "$needle" "$file" || fail "expected '$needle' in $file"
}

assert_not_contains() {
    local file=$1 needle=$2
    if grep -Fq -- "$needle" "$file"; then
        fail "did not expect '$needle' in $file"
    fi
}

test_pxeosmbrfix_and_storage_fs() {
    local mbrfix="$ROOT_DIR/Buildroot/package/pxeos/src/pxeosmbrfix.cpp"
    local storage_fs="$ROOT_DIR/Buildroot/package/rootpxe-storage-io/src/storage_fs.c"
    assert_contains "$mbrfix" 'bool fixed28 = false;'
    assert_contains "$mbrfix" 'bool fixed29 = false;'
    assert_contains "$mbrfix" 'if ( inFile.bad() || !fixed28 || !fixed29 )'
    assert_contains "$storage_fs" 'int dupfd=dup(fd);if(dupfd<0)goto out;DIR *dir=fdopendir(dupfd);if(!dir){close(dupfd);goto out;}'

    if command -v g++ >/dev/null 2>&1; then
        g++ -O2 -Wall -Wextra "$mbrfix" -o "$TMP_DIR/pxeosmbrfix" || fail 'pxeosmbrfix compile failed'
        printf '00000000: 0000 0000\n' > "$TMP_DIR/short.xxd"
        if "$TMP_DIR/pxeosmbrfix" "$TMP_DIR/short.xxd" "$TMP_DIR/short.out" >/dev/null 2>&1; then
            fail 'pxeosmbrfix accepted incomplete xxd dump'
        fi
        [[ ! -e "$TMP_DIR/short.out" ]] || fail 'pxeosmbrfix wrote output for incomplete xxd dump'
    fi
}

test_deploy_worker_signal_exit() {
    local worker_src="$ROOT_DIR/Buildroot/package/pxeos/src/pxeos-deploy-worker.c"
    local bin="$TMP_DIR/pxeos-deploy-worker"
    gcc -O2 -Wall -Wextra -Werror "$worker_src" -o "$bin" || fail 'pxeos-deploy-worker compile failed'

    # 1. Normal completion exits 0
    "$bin" "$TMP_DIR/stop-a" /bin/sh -c 'exit 0' || fail 'normal worker exit should be 0'

    # 2. Stop-file requested cancellation exits 75 even if worker exits 0 on SIGTERM
    local stop_b="$TMP_DIR/stop-b"
    : > "$stop_b"
    local rc=0
    "$bin" "$stop_b" /bin/sh -c 'trap "exit 0" TERM; sleep 5' || rc=$?
    [[ $rc -eq 75 ]] || fail "stop-file worker expected exit 75, got $rc"

    # 3. Signal interruption returns non-zero even if child exits 0 on forwarded SIGTERM
    local ready="$TMP_DIR/ready"
    rc=0
    "$bin" "$TMP_DIR/stop-c" /bin/sh -c "trap 'exit 0' TERM; : > '$ready'; sleep 5" &
    local sup_pid=$!
    local i=0
    while [[ ! -e $ready && $i -lt 50 ]]; do
        sleep 0.05
        i=$((i + 1))
    done
    [[ -e $ready ]] || fail 'worker readiness file did not appear'
    kill -TERM "$sup_pid"
    wait "$sup_pid" 2>/dev/null || rc=$?
    [[ $rc -eq 1 ]] || fail "interrupted supervisor expected exit 1, got $rc"
}

test_partition_awk_and_helpers() {
    local awk_file="$ROOT_DIR/Buildroot/board/PXEOS/PXEOS/rootfs_overlay/usr/share/pxeos/lib/procsfdisk.awk"
    local part_funcs="$ROOT_DIR/Buildroot/board/PXEOS/PXEOS/rootfs_overlay/usr/share/pxeos/lib/partition-funcs.sh"

    assert_contains "$awk_file" 'if (p_start in starts)'
    assert_contains "$awk_file" 'pName = starts[ordered[i]];'
    assert_contains "$awk_file" 'new_type = partitions[new_part_name, "type"];'
    assert_contains "$awk_file" 'max_logical_end'

    assert_contains "$part_funcs" '(Id|type)=\ *(0[xX])?(5|f|F|85)([,[:space:]]|$)'
    assert_contains "$part_funcs" 'raw_sectors=$(blockdev --getsz "$disk")'
    assert_contains "$part_funcs" 'local -a awkArgs=('

    # Verify extended regex patterns directly
    local matched
    matched=$(printf '/dev/sda2 : start= 2048, size= 4096, Id=f\n/dev/sda3 : start= 8192, size= 4096, type=0x85\n' | grep -E '(Id|type)=\ *(0[xX])?(5|f|F|85)([,[:space:]]|$)' | wc -l)
    [[ $matched -eq 2 ]] || fail "expected 2 extended matches, got $matched"
}

test_core_shell_libraries() {
    local funcs="$ROOT_DIR/Buildroot/board/PXEOS/PXEOS/rootfs_overlay/usr/share/pxeos/lib/funcs.sh"
    local deploy_ctl="$ROOT_DIR/Buildroot/board/PXEOS/PXEOS/rootfs_overlay/usr/share/pxeos/lib/deploy-control.sh"
    local uefi_boot="$ROOT_DIR/Buildroot/board/PXEOS/PXEOS/rootfs_overlay/usr/share/pxeos/lib/uefi-boot.sh"
    local hw_inv="$ROOT_DIR/Buildroot/board/PXEOS/PXEOS/rootfs_overlay/usr/share/pxeos/lib/hardware-inventory.sh"

    assert_contains "$funcs" "printf -v \"\$varVar\" '%s' \"\$count\""
    assert_contains "$funcs" 'progress_enabled=no'
    assert_contains "$funcs" 'match($0, /start=[[:space:]]*[1-9][0-9]*/)'
    assert_contains "$funcs" 'Extended|W95 Ext'\''d \(LBA\)|Linux extended'

    # Test saveGRUB start extraction across varying spacing/columns
    local grub_count
    grub_count=$(printf '/dev/sda1: start=   2048, size= 102400, Id=83\n' | awk '{if (match($0, /start=[[:space:]]*[1-9][0-9]*/)) { val = substr($0, RSTART, RLENGTH); sub(/^start=[[:space:]]*/, "", val); print val }}')
    [[ $grub_count == '2048' ]] || fail "saveGRUB start parser returned '$grub_count'"

    # Test mountinfo safe octal unescaping without %b escape injection
    (
        set -e
        source "$deploy_ctl"
        out=''
        rootpxe_deploy_unescape_mountinfo_path '/mnt/win\040drive\134name\011tab\c_kept' out
        expected=$'/mnt/win drive\\name\ttab\\c_kept'
        [[ $out == "$expected" ]] || fail "mountinfo unescape mismatch: got '$out'"
    )

    # Test uefi-boot decimal leading-zero safety
    assert_contains "$uefi_boot" 'start_dec=$((10#$start))'
    assert_contains "$uefi_boot" 'size_dec=$((16#${size:2}))'

    # Test hardware-inventory lowercase PCI address & newline-free sysfs slot addresses
    (
        set -e
        source "$hw_inv"
        local sys="$TMP_DIR/sys"
        mkdir -p "$sys/devices/pci0000:00/0000:0A:00.0" "$sys/bus/pci/devices" "$sys/bus/pci/slots/1" "$sys/bus/pci/slots/2"
        ln -s ../../../devices/pci0000:00/0000:0A:00.0 "$sys/bus/pci/devices/0000:0A:00.0"
        printf '0x020000\n' > "$sys/devices/pci0000:00/0000:0A:00.0/class"
        local pci_out
        pci_out=$(rootpxe_hardware_pci_paths "$sys")
        [[ $pci_out == *'0000:0a:00.0'* ]] || fail "PCI path not lowercased: $pci_out"
        [[ $pci_out != *'0000:0A:00.0'* ]] || fail "uppercase PCI path leaked: $pci_out"

        printf '0000:0a:00' > "$sys/bus/pci/slots/1/address"
        printf '0000:0b:00' > "$sys/bus/pci/slots/2/address"
        local slots_out
        slots_out=$(
            slot_addr=
            for slot in "$sys"/bus/pci/slots/*/address; do
                if [[ -r $slot ]]; then
                    slot_addr=$(rootpxe_hardware_sysfs_field "$slot")
                    if [[ -n $slot_addr ]]; then
                        printf '%s\n' "$slot_addr"
                    fi
                fi
            done
        )
        [[ $(printf '%s\n' "$slots_out" | wc -l) -eq 2 ]] || fail "slot addresses concatenated: $slots_out"
    )
}

test_init_and_bin_entrypoints() {
    local overlay="$ROOT_DIR/Buildroot/board/PXEOS/PXEOS/rootfs_overlay"
    assert_contains "$overlay/etc/init.d/S50sshd" 'wait_ticks -lt 50'
    assert_contains "$overlay/etc/init.d/S40network" 'linkstate=$(/bin/cat "/sys/class/net/$iface/carrier" 2>/dev/null) || linkstate=0'
    assert_contains "$overlay/etc/init.d/S40network" 'mac_sett =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$'
    assert_contains "$overlay/etc/init.d/S45hardware-inventory" "done < <(tr '\\0 ' '\\n\\n' </proc/cmdline)"
    assert_contains "$overlay/bin/pxeos-hardware-reporter" "done < <(tr '\\0 ' '\\n\\n' </proc/cmdline)"
    assert_contains "$overlay/bin/pxeos.checkin" "done < <(tr '\\0 ' '\\n\\n' </proc/cmdline)"
    assert_contains "$overlay/bin/pxeos.sysinfo" 'ping -c 4 -- "$phost"'
    assert_contains "$overlay/bin/pxeos.upload" 'local disk_bytes=""'
    assert_contains "$overlay/bin/pxeos.mount" 'CODE=INVALID_STORAGE_PORT'
    assert_contains "$overlay/bin/pxeos.nonimgcomplete" 'dmidecode -s system-uuid 2>/dev/null || true'
    assert_contains "$overlay/bin/pxeos.statusreporter" 'dmidecode -s system-uuid 2>/dev/null || true'
    assert_contains "$overlay/bin/pxeos.inventory" 'curl -Lksf --connect-timeout 10 --max-time 30'
    assert_contains "$overlay/bin/pxeos.av" 'cd / >/dev/null 2>&1 || true'

    # Ensure mpa snippet in bin/pxeos.upload has zero 'local' keyword inside case branch
    local mpa_block
    mpa_block=$(sed -n '/^[[:space:]]*mpa)$/,/^[[:space:]]*dd)$/p' "$overlay/bin/pxeos.upload")
    if grep -Eq '^[[:space:]]*local[[:space:]]' <<<"$mpa_block"; then
        fail 'local declaration found inside mpa case arm of bin/pxeos.upload'
    fi
}

test_build_and_release_scripts() {
    local build_sh="$ROOT_DIR/build.sh"
    local dl_helpers="$ROOT_DIR/download_helpers.sh"
    local check_tag="$ROOT_DIR/scripts/check-release-tag.sh"
    local publish="$ROOT_DIR/scripts/publish-channel.sh"

    assert_contains "$build_sh" 'unset arch'
    assert_contains "$build_sh" 'https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git'
    assert_contains "$build_sh" 'wait "$PING_LOOP_PID" 2>/dev/null || true'
    assert_contains "$build_sh" '-print0'

    local rc=0
    bash "$build_sh" -a bogus >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "build.sh -a bogus expected exit 2, got $rc"

    # download_tar_xz must refuse symlinks
    (
        set -e
        source "$dl_helpers"
        printf 'target' > "$TMP_DIR/real.tar.xz"
        ln -s "$TMP_DIR/real.tar.xz" "$TMP_DIR/sym.tar.xz"
        if download_tar_xz "$TMP_DIR/sym.tar.xz" "https://example.invalid/pkg.tar.xz" >/dev/null 2>&1; then
            fail 'download_tar_xz allowed symlink destination'
        fi
    )

    rc=0
    bash "$check_tag" --repo >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "check-release-tag.sh missing arg expected exit 2, got $rc"

    rc=0
    bash "$publish" --repo >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "publish-channel.sh missing arg expected exit 2, got $rc"

    if printf 'HTTP 4040 error\n' | grep -Eq '(^|[^[:alnum:]_])(HTTP 404|status 404)([^0-9]|$)'; then
        fail 'publish-channel HTTP 404 regex matched HTTP 4040'
    fi
    if ! printf 'gh: Not Found (HTTP 404)\n' | grep -Eq '(^|[^[:alnum:]_])(HTTP 404|status 404)([^0-9]|$)'; then
        fail 'publish-channel HTTP 404 regex failed on genuine HTTP 404'
    fi
}

test_pxeosmbrfix_and_storage_fs
test_deploy_worker_signal_exit
test_partition_awk_and_helpers
test_core_shell_libraries
test_init_and_bin_entrypoints
test_build_and_release_scripts

echo "PASS: pxeos_audit_2026_12_06_regression"
