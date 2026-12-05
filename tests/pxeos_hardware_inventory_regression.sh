#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
. "$root/tests/task-http-test-support.sh"
overlay="$root/Buildroot/board/PXEOS/PXEOS/rootfs_overlay"
library="$overlay/usr/share/pxeos/lib/hardware-inventory.sh"
checkin="$overlay/bin/pxeos.checkin"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ -f $library ]] || fail 'missing hardware inventory library'

mkdir -p "$tmp/bin" "$tmp/sys/class/net" "$tmp/sys/bus/pci/slots/2" "$tmp/sys/firmware/dmi/tables"
for entry in 'lan0 0000:03:00.0 02:00:00:00:01:01 2500' 'lan1 0000:04:00.0 02:00:00:00:02:02 1000'; do
    read -r interface address interface_mac speed <<<"$entry"
    mkdir -p "$tmp/sys/devices/$address" "$tmp/sys/class/net/$interface"
    ln -s "../../../devices/$address" "$tmp/sys/class/net/$interface/device"
    printf '%s\n' "$interface_mac" >"$tmp/sys/class/net/$interface/address"
    printf '%s\n' "$speed" >"$tmp/sys/class/net/$interface/speed"
done
mkdir -p "$tmp/sys/class/net/bridge0"
printf '%s\n' '02:00:00:00:02:02' >"$tmp/sys/class/net/bridge0/address"
printf '%s\n' '0000:03:00' >"$tmp/sys/bus/pci/slots/2/address"
gpu_path="devices/pci0000:00/0000:00:1c.0/0000:01:00.0"
mkdir -p "$tmp/sys/bus/pci/devices" "$tmp/sys/$gpu_path"
ln -s "../../../$gpu_path" "$tmp/sys/bus/pci/devices/0000:01:00.0"
printf '%s\n' 0x030200 >"$tmp/sys/$gpu_path/class"

cat >"$tmp/dmi" <<'EOF'
Handle 0x0004, DMI type 4, 48 bytes
Processor Information
	Socket Designation: CPU0
	Version: Intel Xeon Silver 4210
	Status: Populated, Enabled
	Core Count: 10
	Core Enabled: 10
	Thread Count: 20

Handle 0x0005, DMI type 4, 48 bytes
Processor Information
	Socket Designation: CPU1
	Version: Intel Xeon Silver 4210
	Status: Populated, Enabled
	Core Count: 10
	Core Enabled: 8
	Thread Count: 20
	Thread Enabled: 16

Handle 0x0006, DMI type 4, 48 bytes
Processor Information
	Socket Designation: CPU2
	Status: Unpopulated

Handle 0x0007, DMI type 17, 40 bytes
Memory Device
	Size: 32 GB
	Locator: DIMM A2
	Type: DDR4
	Speed: 3200 MT/s
	Part Number: KSM32RD4/32MEI
	Serial Number: private-memory-serial

Handle 0x0008, DMI type 17, 40 bytes
Memory Device
	Size: 16 GB
	Locator: DIMM B2
	Type: DDR4
	Speed: 3200 MT/s
	Configured Memory Speed: 2666 MT/s
	Part Number: Other-DIMM

Handle 0x0009, DMI type 17, 40 bytes
Memory Device
	Size: No Module Installed
	Locator: DIMM A1
	Part Number: Not Specified

Handle 0x000A, DMI type 9, 24 bytes
System Slot Information
	Designation: PCIe x16
	Bus Address: 0000:00:1c.0

Handle 0x000B, DMI type 41, 11 bytes
Onboard Device
	Reference Designation: Display
	Type: Video
	Status: Enabled
	Bus Address: 0000:02:00.0

Handle 0x000C, DMI type 41, 11 bytes
Onboard Device
	Reference Designation: LAN
	Type: Ethernet
	Status: Enabled
	Bus Address: 0000:04:00.0
EOF

cat >"$tmp/lspci.txt" <<'EOF'
Slot:	0000:00:00.0
Class:	Host bridge [0600]
Vendor:	Intel Corporation [8086]
Device:	Sky Lake-E Host Bridge [2020]

Slot:	0000:01:00.0
Class:	3D controller [0302]
Vendor:	NVIDIA Corporation [10de]
Device:	GP104GL [Tesla P4] [1bb3]
SVendor:	NVIDIA Corporation [10de]
SDevice:	Tesla P4 [1bb3]

Slot:	0000:02:00.0
Class:	VGA compatible controller [0300]
Vendor:	ASPEED [1a03]
Device:	AST2500 [2000]

Slot:	0000:03:00.0
Class:	Ethernet controller [0200]
Vendor:	Realtek [10ec]
Device:	RTL8125 [8125]

Slot:	0000:04:00.0
Class:	Ethernet controller [0200]
Vendor:	Intel [8086]
Device:	I225-V [15f3]
EOF

cat >"$tmp/lsblk.json" <<'EOF'
{"blockdevices":[
  {"path":"/dev/nvme0n1","type":"disk","tran":"nvme","size":"1000204886016","model":"Samsung SSD 980 PRO "},
  {"path":"/dev/nbd0","type":"disk","size":1024,"model":"Remote disk"},
  {"path":"/dev/loop0","type":"loop","size":1024},
  {"path":"/dev/sr0","type":"disk","size":1024,"model":"Optical"},
  {"path":"/dev/sda","type":"disk","tran":"sata","size":500107862016,"model":"Crucial MX500","children":[{"path":"/dev/sda1","type":"part","size":1024}]},
  {"path":"/dev/sda","type":"disk","tran":"sata","size":500107862016,"model":"Crucial MX500"}
]}
EOF
printf '%s\n' 'quiet mac=02:00:00:00:01:01 pxe_boot_mac=020000000202' >"$tmp/cmdline"
: >"$tmp/cpuinfo"
cat >"$tmp/bin/dmidecode" <<'EOF'
#!/usr/bin/env bash
cat "$HARDWARE_DMI"
EOF
cat >"$tmp/bin/lspci" <<'EOF'
#!/usr/bin/env bash
seen_dvmm=0
seen_nn=0
while (($# > 0)); do
    case "$1" in
        -Dvmm) seen_dvmm=1 ;;
        -nn) seen_nn=1 ;;
        -i)
            shift
            [[ -n ${1:-} ]] || exit 2
            ;;
        *) exit 2 ;;
    esac
    shift
done
[[ $seen_dvmm -eq 1 && $seen_nn -eq 1 ]] || exit 2
cat "$HARDWARE_LSPCI"
EOF
cat >"$tmp/bin/lsblk" <<'EOF'
#!/usr/bin/env bash
cat "$HARDWARE_LSBLK"
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$HARDWARE_REQUEST.native"
task_http_test_decode_curl_args "$@"
printf '%s\n' "${task_http_test_curl_args[@]}" >"$HARDWARE_REQUEST"
exit 22
EOF
chmod +x "$tmp/bin/"*

export PATH="$tmp/bin:$PATH" HARDWARE_DMI="$tmp/dmi" HARDWARE_LSPCI="$tmp/lspci.txt" HARDWARE_LSBLK="$tmp/lsblk.json"
. "$overlay/usr/share/pxeos/lib/disk-health.sh"
. "$library"
rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/report"

jq -e '
    .version == 1 and .pxeBootMac == "020000000202" and
    ([.devices[] | select(.kind == "cpu") | [.location, .model, .cores, .threads]] ==
      [["CPU0", "Intel Xeon Silver 4210", 10, 20], ["CPU1", "Intel Xeon Silver 4210", 8, 16]]) and
    ([.devices[] | select(.kind == "memory") | [.location, .model, .capacityBytes, .memoryType, .speedMTs]] ==
      [["DIMM A2", "KSM32RD4/32MEI", 34359738368, "DDR4", 3200], ["DIMM B2", "Other-DIMM", 17179869184, "DDR4", 2666]]) and
    ([.devices[] | select(.kind == "disk") | [.location, .model, .capacityBytes, .transport]] ==
      [["/dev/nvme0n1", "Samsung SSD 980 PRO", 1000204886016, "nvme"], ["/dev/sda", "Crucial MX500", 500107862016, "sata"]]) and
    ([.devices[] | select(.kind == "gpu") | [.model, .attachment, has("videoMemoryBytes")]] ==
      [["NVIDIA Corporation GP104GL [Tesla P4]", "discrete", false], ["ASPEED AST2500", "integrated", false]]) and
    ([.devices[] | select(.kind == "nic") | [.model, .attachment, .mac, .linkMbps, has("pxe")]] ==
      [["Realtek RTL8125", "pcie", "020000000101", 2500, false], ["Intel I225-V", "onboard", "020000000202", 1000, false]])
' "$tmp/report" >/dev/null || fail 'multi-device report, order, metadata or boot MAC mismatch'
! grep -Fq 'private-' "$tmp/report" || fail 'device serial number leaked'

# dmidecode 3.7 emits binary unit names in SMBIOS Type 17 records.
handle=16
while IFS='|' read -r size locator model; do
    printf 'Handle 0x%04X, DMI type 17, 40 bytes\nMemory Device\n\tSize: %s\n\tLocator: %s\n\tType: DRAM\n\tSpeed: 4800 MT/s\n\tPart Number: %s\n\n' \
        "$handle" "$size" "$locator" "$model"
    handle=$((handle + 1))
done >"$tmp/dmi-memory-units" <<'EOF'
2048 MiB|RAM slot #0|VMW-2048MB
2 GiB|RAM slot #1|VMW-2048MB
512 KiB|DIMM A|Example DIMM
1 TiB|DIMM B|Example DIMM
Unknown|RAM slot #2|VMW-2048MB
0 MiB|RAM slot #3|Not Specified
EOF
HARDWARE_DMI="$tmp/dmi-memory-units" rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/memory-units"
jq -e '
    [.devices[] | select(.kind == "memory") |
      [.location, .model, .capacityBytes, .memoryType, .speedMTs, has("capacityBytes")]] ==
      [["RAM slot #0", "VMW-2048MB", 2147483648, "DRAM", 4800, true],
       ["RAM slot #1", "VMW-2048MB", 2147483648, "DRAM", 4800, true],
       ["DIMM A", "Example DIMM", 524288, "DRAM", 4800, true],
       ["DIMM B", "Example DIMM", 1099511627776, "DRAM", 4800, true],
       ["RAM slot #2", "VMW-2048MB", null, "DRAM", 4800, false]]
' "$tmp/memory-units" >/dev/null || fail 'SMBIOS memory size units, unknown capacity or empty slot mismatch'

# Missing DMI still allows known Linux CPU topology, disks, GPUs and NICs.
mkdir -p "$tmp/sys/devices/system/cpu/"{cpu0,cpu1,cpu2}/topology
for cpu in 0 1 2; do
    printf '%s\n' 0 >"$tmp/sys/devices/system/cpu/cpu$cpu/topology/physical_package_id"
    printf '%s\n' "$((cpu / 2))" >"$tmp/sys/devices/system/cpu/cpu$cpu/topology/core_id"
done
printf '%s\n' 'model name : Example ARM CPU' >"$tmp/cpuinfo"
printf '%s\n' 'quiet mac=02:00:00:00:01:01' >"$tmp/legacy-cmdline"
mv "$tmp/sys/firmware/dmi" "$tmp/arm-dmi"
HARDWARE_DMI=/dev/null rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/legacy-cmdline" >"$tmp/partial"
mv "$tmp/arm-dmi" "$tmp/sys/firmware/dmi"
jq -e '
    (has("pxeBootMac") | not) and
    ([.devices[] | select(.kind == "cpu") | [.model,.cores,.threads]] == [["Example ARM CPU",2,3]]) and
    ([.devices[] | select(.kind == "gpu") | has("attachment")] == [false,false]) and
    ([.devices[] | select(.kind == "nic") | .attachment] == ["pcie",null])
' "$tmp/partial" >/dev/null || fail 'fallback topology, unknown classification or legacy boot MAC'

printf '%s\n' 'pxe_boot_mac=bad pxe_boot_mac=020000000202' >"$tmp/ambiguous-cmdline"
rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/ambiguous-cmdline" >"$tmp/ambiguous"
jq -e 'has("pxeBootMac") | not' "$tmp/ambiguous" >/dev/null || fail 'ambiguous boot parameter accepted'

sed -e $'s/Slot:\t0000:01:00.0/Slot:\t0000:07:00.0/' -e $'s/Device:\tRTL8125 \\[8125\\]/Device:\tDevice [8125]/' "$tmp/lspci.txt" >"$tmp/lspci-incomplete.txt"
jq 'del(.blockdevices[0].model)' "$tmp/lsblk.json" >"$tmp/lsblk-incomplete.json"
HARDWARE_LSPCI="$tmp/lspci-incomplete.txt" HARDWARE_LSBLK="$tmp/lsblk-incomplete.json" \
    rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/incomplete"
jq -e '
    ([.devices[] | select(.kind == "disk") | [.location, .model]] == [["/dev/nvme0n1",null],["/dev/sda","Crucial MX500"]]) and
    ([.devices[] | select(.kind == "gpu") | [.model, .attachment]] == [["NVIDIA Corporation GP104GL [Tesla P4]",null],["ASPEED AST2500","integrated"]]) and
    ([.devices[] | select(.kind == "nic") | [.mac, .model]] == [["020000000101",null],["020000000202","Intel I225-V"]])
' "$tmp/incomplete" >/dev/null || fail 'missing hardware facts dropped devices or changed order'

mkdir "$tmp/empty-sys"
HARDWARE_DMI=/dev/null HARDWARE_LSPCI=/dev/null HARDWARE_LSBLK=/dev/null \
    rootpxe_collect_hardware_inventory "$tmp/empty-sys" /dev/null "$tmp/legacy-cmdline" >"$tmp/empty" || fail 'empty sources did not produce a valid empty report'
jq -e '.version == 1 and .devices == []' "$tmp/empty" >/dev/null || fail 'empty sources are not an empty snapshot'

jq -n '{blockdevices:[range(129) | {type:"disk",path:("/dev/sd"+tostring),size:1}]}' >"$tmp/oversized"
if HARDWARE_LSBLK="$tmp/oversized" rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/refused"; then
    fail 'device limit must refuse the report without truncating it'
fi
[[ ! -s $tmp/refused ]] || fail 'oversized inventory produced output'

# Missing or failed sources remove only their own facts from the new report.
mv "$tmp/sys/firmware/dmi" "$tmp/dmi-sys"
rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/no-dmi-report" || fail 'platform without DMI did not report supported hardware'
mv "$tmp/dmi-sys" "$tmp/sys/firmware/dmi"
HARDWARE_DMI="$tmp/nonexistent" rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/bad-dmi-report" || fail 'failed DMI prevented fallback'
jq -e '([.devices[] | select(.kind == "memory")] | length == 0) and ([.devices[] | select(.kind == "cpu" or .kind == "disk")] | length > 0)' "$tmp/bad-dmi-report" >/dev/null || fail 'DMI failure did not preserve other current facts'
HARDWARE_LSPCI="$tmp/nonexistent" rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/bad-lspci-report" || fail 'failed lspci prevented other facts'
jq -e '([.devices[] | select(.kind == "gpu")] | length == 0) and ([.devices[] | select(.kind == "disk" or .kind == "nic")] | length > 0)' "$tmp/bad-lspci-report" >/dev/null || fail 'lspci failure did not clear GPU or preserve current disks and NICs'
printf 'not valid lspci\n\ngarbage\n' >"$tmp/corrupt-lspci.txt"
HARDWARE_LSPCI="$tmp/corrupt-lspci.txt" rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/corrupt-lspci-report" || fail 'corrupt lspci output broke collection'
jq -e '([.devices[] | select(.kind == "gpu")] | length == 0) and ([.devices[] | select(.kind == "disk" or .kind == "nic")] | length > 0)' "$tmp/corrupt-lspci-report" >/dev/null || fail 'corrupt lspci did not clear GPU or preserve current disks and NICs'
printf '%s\n' '{"blockdevices":[]}' >"$tmp/no-disks"
HARDWARE_LSBLK="$tmp/no-disks" rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/no-disks-report" || fail 'valid diskless enumeration failed'
jq -e '[.devices[] | select(.kind == "disk")] | length == 0' "$tmp/no-disks-report" >/dev/null || fail 'diskless enumeration included disks'
for invalid in 'not json' '{"blockdevices":[{"type":"disk"}]}'; do
    printf '%s\n' "$invalid" >"$tmp/bad-disks"
    HARDWARE_LSBLK="$tmp/bad-disks" rootpxe_collect_hardware_inventory "$tmp/sys" "$tmp/cpuinfo" "$tmp/cmdline" >"$tmp/bad-disks-report" || fail 'bad disk source prevented other facts'
    jq -e '([.devices[] | select(.kind == "disk")] | length == 0) and ([.devices[] | select(.kind == "cpu" or .kind == "gpu")] | length > 0)' "$tmp/bad-disks-report" >/dev/null || fail 'bad disk source did not clear disk or preserve other facts'
done

# VirtIO-PCI NICs, USB NICs, unknown PCI IDs, and subsystem fallbacks.
mkdir -p "$tmp/ext-sys/devices/pci0000:00/0000:00:05.0/virtio0" "$tmp/ext-sys/class/net/lan2" \
    "$tmp/ext-sys/devices/pci0000:00/0000:00:14.0/usb1/1-2/1-2:1.0" "$tmp/ext-sys/class/net/usb0" \
    "$tmp/ext-sys/devices/0000:06:00.0" "$tmp/ext-sys/class/net/lan3" \
    "$tmp/ext-sys/devices/0000:07:00.0" "$tmp/ext-sys/class/net/lan4" \
    "$tmp/ext-sys/bus/pci/slots/4"
ln -s "../../../devices/pci0000:00/0000:00:05.0/virtio0" "$tmp/ext-sys/class/net/lan2/device"
printf '%s\n' '02:00:00:00:03:03' >"$tmp/ext-sys/class/net/lan2/address"
printf '%s\n' '10000' >"$tmp/ext-sys/class/net/lan2/speed"
ln -s "../../../devices/pci0000:00/0000:00:14.0/usb1/1-2/1-2:1.0" "$tmp/ext-sys/class/net/usb0/device"
printf '%s\n' '02:00:00:00:04:04' >"$tmp/ext-sys/class/net/usb0/address"
printf '%s\n' '1000' >"$tmp/ext-sys/class/net/usb0/speed"
printf '%s\n' '0bda' >"$tmp/ext-sys/devices/pci0000:00/0000:00:14.0/usb1/1-2/idVendor"
printf '%s\n' '8153' >"$tmp/ext-sys/devices/pci0000:00/0000:00:14.0/usb1/1-2/idProduct"
printf '%s\n' 'Realtek' >"$tmp/ext-sys/devices/pci0000:00/0000:00:14.0/usb1/1-2/manufacturer"
printf '%s\n' 'USB 10/100/1000 LAN' >"$tmp/ext-sys/devices/pci0000:00/0000:00:14.0/usb1/1-2/product"
printf '%s\n' '0000:00:14' >"$tmp/ext-sys/bus/pci/slots/4/address"
ln -s "../../../devices/0000:06:00.0" "$tmp/ext-sys/class/net/lan3/device"
printf '%s\n' '02:00:00:00:05:05' >"$tmp/ext-sys/class/net/lan3/address"
ln -s "../../../devices/0000:07:00.0" "$tmp/ext-sys/class/net/lan4/device"
printf '%s\n' '02:00:00:00:06:06' >"$tmp/ext-sys/class/net/lan4/address"

cat >"$tmp/ext-lspci.txt" <<'EOF'
Slot:	0000:00:05.0
Class:	Ethernet controller [0200]
Vendor:	Red Hat, Inc. [1af4]
Device:	Virtio network device [1000]

Slot:	0000:00:14.0
Class:	USB controller [0c03]
Vendor:	Intel Corporation [8086]
Device:	USB 3.1 xHCI Host Controller [a36d]

Slot:	0000:06:00.0
Class:	Ethernet controller [0200]
Vendor:	Intel Corporation [8086]
Device:	Device [9999]
SVendor:	Unknown vendor [17aa]
SDevice:	Device [3135]

Slot:	0000:07:00.0
Class:	Ethernet controller [0200]
Vendor:	Intel Corporation [8086]
Device:	Device [9999]
SVendor:	Dell [1028]
SDevice:	X710 rNDC [0012]
EOF
HARDWARE_DMI=/dev/null HARDWARE_LSPCI="$tmp/ext-lspci.txt" HARDWARE_LSBLK="$tmp/no-disks" \
    rootpxe_collect_hardware_inventory "$tmp/ext-sys" /dev/null "$tmp/legacy-cmdline" >"$tmp/ext-report"
jq -e '
    ([.devices[] | select(.kind == "nic") | [.mac, (.model // null), (.attachment // null)]] | sort_by(.[0])) ==
      [["020000000303", "Red Hat, Inc. Virtio network device", null],
       ["020000000404", "Realtek USB 10/100/1000 LAN", null],
       ["020000000505", null, null],
       ["020000000606", "Dell X710 rNDC", null]]
' "$tmp/ext-report" >/dev/null || fail 'VirtIO, USB NIC, unknown PCI ID or subsystem fallback mismatch'

HARDWARE_DMI=/dev/null HARDWARE_LSPCI="$tmp/nonexistent" HARDWARE_LSBLK="$tmp/no-disks" \
    rootpxe_collect_hardware_inventory "$tmp/ext-sys" /dev/null "$tmp/legacy-cmdline" >"$tmp/ext-failed-lspci"
jq -e '
    ([.devices[] | select(.kind == "nic" and .mac == "020000000404") | .model] == ["Realtek USB 10/100/1000 LAN"]) and
    ([.devices[] | select(.kind == "gpu")] | length == 0)
' "$tmp/ext-failed-lspci" >/dev/null || fail 'USB NIC sysfs model lost when lspci fails'

# The reporter runs with the existing authenticated task context, sends the
# binding MAC separately from the measured PXE NIC, and isolates transport errors.
rootpxe_collect_hardware_inventory() { cat "$tmp/report"; }
rootpxe_require_task_context() { [[ $taskid == 7 && -n $task_token ]]; }
rootpxe_console_message() { printf '%s\n' "$*" >>"$tmp/console"; }
taskType=capture taskid=7 task_token=test-private-token mac=02:00:00:00:01:01
rootpxe_api='https://example.invalid/pxe/v1/'
export HARDWARE_REQUEST="$tmp/request"
rootpxe_send_hardware_inventory || fail 'upload failure changed task result'
grep -Fxq 'taskid=7' "$tmp/request" || fail 'missing task id'
grep -Fxq 'mac=02:00:00:00:01:01' "$tmp/request" || fail 'missing binding MAC'
grep -Fxq 'https://example.invalid/pxe/v1/inventory' "$tmp/request" || fail 'wrong inventory URL'
grep '^hardwareInventory=' "$tmp/request" | cut -d= -f2- | jq -e '.pxeBootMac == "020000000202"' >/dev/null
grep -Fxq "token=$task_token" "$tmp/request" || fail 'task token did not reach the authenticated request'
! grep -Fq "$task_token" "$tmp/request.native" || fail 'task token leaked to native argv'
! grep -Fq "$task_token" "$tmp/console" || fail 'task token leaked to console'

: >"$tmp/request"
taskType=inventory rootpxe_send_hardware_inventory
task_token='' rootpxe_send_hardware_inventory
[[ ! -s $tmp/request ]] || fail 'reported outside authenticated capture/deploy'
rootpxe_collect_hardware_inventory() { return 1; }
rootpxe_send_hardware_inventory || fail 'missing tools changed task result'
[[ ! -s $tmp/request ]] || fail 'empty/failed collector posted a report'

health_line=$(grep -n '^[[:space:]]*rootpxe_report_disk_health_after_checkin$' "$checkin" | cut -d: -f1)
hardware_line=$(grep -n '^[[:space:]]*rootpxe_send_hardware_inventory$' "$checkin" | cut -d: -f1)
[[ -n $health_line && -n $hardware_line && $hardware_line -lt $health_line ]] || fail 'hardware report must precede the disk gate'
printf 'PASS: PXEOS hardware inventory regression\n'
