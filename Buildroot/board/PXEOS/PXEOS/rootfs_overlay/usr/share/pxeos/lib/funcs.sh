#!/bin/bash
export initversion=unbuilt
rootpxe_source_core_library() {
    local library="$1" path="/usr/share/pxeos/lib/$1"
    [[ -r $path ]] || path="$(dirname "${BASH_SOURCE[0]}")/$library"
    [[ -r $path ]] || { printf '[ERROR] Required PXEOS library unavailable: %s\n' "$library" >&2; return 1; }
    . "$path" || { printf '[ERROR] Required PXEOS library failed: %s\n' "$library" >&2; return 1; }
}
rootpxe_log_paths_lib=/usr/share/pxeos/lib/log-paths.sh
[[ -r $rootpxe_log_paths_lib ]] || rootpxe_log_paths_lib="$(dirname "${BASH_SOURCE[0]}")/log-paths.sh"
. "$rootpxe_log_paths_lib" || { printf '[ERROR] Required PXEOS library failed: log-paths.sh\n' >&2; return 1; }
rootpxe_source_core_library partition-funcs.sh || return 1
rootpxe_source_core_library restore-preflight.sh || return 1
rootpxe_source_core_library capture-recovery.sh || return 1
rootpxe_source_core_library deployment-identity.sh || return 1
rootpxe_source_core_library cloud-init.sh || return 1
rootpxe_source_core_library linux-hostname.sh || return 1
rootpxe_source_core_library uefi-boot.sh || return 1
rootpxe_source_core_library task-http.sh || return 1
rootpxe_source_core_library disk-health.sh || return 1
rootpxe_source_core_library hardware-inventory.sh || return 1
rootpxe_message_format_lib=/usr/share/pxeos/lib/message-format.sh
[[ -r $rootpxe_message_format_lib ]] || rootpxe_message_format_lib="$(dirname "${BASH_SOURCE[0]}")/message-format.sh"
[[ ! -r $rootpxe_message_format_lib ]] || . "$rootpxe_message_format_lib"
rootpxe_display_metadata_lib=/usr/share/pxeos/lib/display-metadata.sh
[[ -r $rootpxe_display_metadata_lib ]] || rootpxe_display_metadata_lib="$(dirname "${BASH_SOURCE[0]}")/display-metadata.sh"
[[ -r $rootpxe_display_metadata_lib ]] && . "$rootpxe_display_metadata_lib"
rootpxe_windows_display_registry_lib=/usr/share/pxeos/lib/windows-display-registry.sh
[[ -r $rootpxe_windows_display_registry_lib ]] || rootpxe_windows_display_registry_lib="$(dirname "${BASH_SOURCE[0]}")/windows-display-registry.sh"
[[ -r $rootpxe_windows_display_registry_lib ]] && . "$rootpxe_windows_display_registry_lib"
rootpxe_progress_lib=/usr/share/pxeos/lib/partclone-progress.sh
[[ -r $rootpxe_progress_lib ]] || rootpxe_progress_lib="$(dirname "${BASH_SOURCE[0]}")/partclone-progress.sh"
. "$rootpxe_progress_lib" || { printf '[ERROR] Required PXEOS library failed: partclone-progress.sh\n' >&2; return 1; }
# 分区进度是旁路遥测；业务流程仅追加状态事件，statusreporter 是快照唯一写者。
# 这样采样不会并发覆盖完成状态，缺少 jq、队列写入或上报失败也不影响成像。
rootpxe_partition_progress_initialize_runtime() {
    rm -f -- /tmp/pxeos.data-phase
    [[ ${rootpxe_partition_progress_enabled:-no} == yes ]] || return 0
    rm -f -- /tmp/pxeos.partition-progress.json /tmp/pxeos.partition-progress.json.tmp
    rm -rf -- /tmp/pxeos.partition-progress.events
    mkdir -p /tmp/pxeos.partition-progress.events >/dev/null 2>&1 || true
    return 0
}
rootpxe_partition_progress_queue_event() {
    local event="$1" key="${2:-}" status="${3:-}" percent="${4:--}" message="${5:-}" run="${6:-}" generation="${7:-}" dir=/tmp/pxeos.partition-progress.events tmp sequence counter current
    command -v jq >/dev/null 2>&1 || return 0
    [[ ${rootpxe_partition_progress_enabled:-no} == yes ]] || return 0
    mkdir -p "$dir" >/dev/null 2>&1 || return 0
    counter="$dir/.sequence"; current=$(cat "$counter" 2>/dev/null || true); [[ $current =~ ^[0-9]+$ ]] || current=0
    sequence=$(printf '%010d' "$((current + 1))")
    printf '%s\n' "$((current + 1))" >"${counter}.tmp" 2>/dev/null && mv "${counter}.tmp" "$counter" || return 0
    tmp=$(mktemp "$dir/.event-${sequence}.XXXXXX" 2>/dev/null) || return 0
    jq -cn --arg event "$event" --arg key "$key" --arg status "$status" --arg message "${message//$'\n'/ }" --arg run "$run" --arg generation "$generation" --argjson percent "$( [[ $percent =~ ^[0-9]{1,3}$ ]] && printf '%s' "$percent" || printf 'null' )" '{event:$event,key:$key,status:$status,percent:$percent,message:$message,run:$run,generation:$generation}' >"$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 0; }
    mv "$tmp" "$dir/event-${sequence}.json" >/dev/null 2>&1 || rm -f -- "$tmp"
    return 0
}
rootpxe_partition_progress_source_metadata() (
    # Capture runs before it has published image metadata, so source device
    # facts are authoritative.  Deployment must instead use immutable schema
    # or captured MPA sidecars and never inspect an empty/resized target.
    local disk_number="$1" number="$2" part="$3" source_bytes=0 fs='' role='' schema_kind='' table_file table_size table_sector table_type="" table_meta swap_file is_capture=no
    [[ ${type:-} =~ ^([Uu][Pp]|up)$ || ${pxeType:-} =~ ^([Uu][Pp]|up)$ ]] && is_capture=yes
    if [[ $is_capture == yes ]]; then
        source_bytes=$(blockdev --getsize64 "$part" 2>/dev/null || true)
        [[ $source_bytes =~ ^[1-9][0-9]*$ ]] || source_bytes=0
        fs=$(blkid -s TYPE -o value "$part" 2>/dev/null | tr -d '\r\n' || true)
        getPartType "$part" >/dev/null 2>&1 || true
        table_type=${parttype:-}
    else
        if [[ -r ${originalSchemaFile:-} ]]; then
            IFS='|' read -r source_bytes fs role schema_kind < <(jq -r --argjson number "$number" '
              .logicalSectorBytes as $sector |
              [.partitions[]? | select(.number == $number)][0] as $part |
              if $part == null then empty else
                [($part.originalBytes // (($part.originalSectors // 0) * $sector)), ($part.fs // ""), ($part.role // ""), ($part.kind // "")] | join("|")
              end' "$originalSchemaFile" 2>/dev/null)
        fi
        table_file="${imagePath:-}/d${disk_number}.partitions"
        if [[ ! $source_bytes =~ ^[1-9][0-9]*$ && -r $table_file ]]; then
            table_meta=$(awk -v wanted="$number" '
              /^sector-size:[[:space:]]*/ { sector=$2 }
              /start=/ {
                name=$1; sub(/:.*/, "", name); suffix=name; sub(/^.*[^0-9]/, "", suffix)
                if (suffix != wanted) next
                row=$0; size=""; type=""
                if (match(row, /size=[[:space:]]*[0-9]+/)) { size=substr(row, RSTART); sub(/^size=[[:space:]]*/, "", size); sub(/[,[:space:]].*$/, "", size) }
                if (match(row, /type=[[:space:]]*[^,[:space:]]+/)) { type=substr(row, RSTART); sub(/^type=[[:space:]]*/, "", type); sub(/[,[:space:]].*$/, "", type) }
              }
              END { if (size ~ /^[1-9][0-9]*$/ && sector ~ /^[1-9][0-9]*$/) printf "%s\t%s\t%s\n", size, sector, type }
            ' "$table_file" 2>/dev/null)
            IFS=$'\t' read -r table_size table_sector table_type <<<"$table_meta"
            [[ $table_size =~ ^[1-9][0-9]*$ && $table_sector =~ ^[1-9][0-9]*$ ]] && source_bytes=$((table_size * table_sector))
        fi
        swap_file="${imagePath:-}/d${disk_number}.original.swapuuids"
        [[ -r $swap_file ]] && awk -v number="$number" '$1 == number || $1 == "a" number { found=1; exit } END { exit(found ? 0 : 1) }' "$swap_file" 2>/dev/null && fs=swap
    fi
    case "${role:-$schema_kind}:${schema_kind}:${table_type,,}" in
        extended_container:*|*:extended:*|*:*:5|*:*:f|*:*:85|*:*:0x5|*:*:0xf|*:*:0x85) schema_kind=container ;;
        *) schema_kind=partition ;;
    esac
    if [[ $fs == swap || $role == swap ]]; then fs=swap; schema_kind=swap; source_bytes=0; fi
    [[ $source_bytes =~ ^[0-9]+$ ]] || source_bytes=0
    printf '%s|%s|%s\n' "$source_bytes" "$fs" "$schema_kind"
)
rootpxe_partition_progress_plan_disk() (
    [[ ${rootpxe_partition_progress_enabled:-no} == yes ]] || return 0
    local disk="$1" disk_number="$2" part number source_bytes fs source_kind items='[]' plan tmp kind item_status item_message lv_name lv_uuid lv_path lv_size lv_fs parent_key capture_group capture_facts capture_lv_facts capture_vg
    command -v jq >/dev/null 2>&1 || return 0
    [[ ${progress_attempt:-} =~ ^[1-9][0-9]*$ ]] || return 0
    getPartitions "$disk" || return 0
    for part in $parts; do
        getPartitionNumber "$part" || return 0; number=$part_number
        IFS='|' read -r source_bytes fs source_kind < <(rootpxe_partition_progress_source_metadata "$disk_number" "$number" "$part")
        kind=$source_kind; [[ $kind == container ]] && source_bytes=0; item_status=pending; item_message=''
        if [[ ${imgPartitionType:-all} != all && ${imgPartitionType:-} != "$number" ]]; then
            item_status=skipped; item_message='未选择此分区'
        elif [[ $kind == container ]]; then
            item_status=skipped; item_message='扩展分区容器'
        fi
        # Capture plans are immutable. A PV without every prepared LV fact
        # would publish a misleading container-only denominator, so reject it
        # before adding any item or replacing the prior snapshot.
        if rootpxe_lvm_is_pv_partition "$part"; then
            capture_group=$(rootpxe_lvm_capture_group_for_partition "$number" 2>/dev/null || true)
            [[ -n $capture_group ]] || return 1
        else
            capture_group=""
        fi
        if [[ -n $capture_group ]]; then
            IFS='|' read -r capture_facts capture_lv_facts capture_vg <<<"$capture_group"
            [[ -r $capture_lv_facts ]] || return 1
            awk -F'|' 'NF == 5 && $1 != "" && $2 != "" && $3 ~ /^\/dev\// && $4 ~ /^[1-9][0-9]*$/ && $5 ~ /^(ext2|ext3|ext4|xfs|swap)$/ && !seen_uuid[$2]++ && !seen_path[$3]++ { count++; next } { bad=1 } END { exit(count > 0 && !bad ? 0 : 1) }' "$capture_lv_facts" || return 1
            kind=container; source_bytes=0; item_status=pending; item_message=''
        fi
        [[ -r ${rootpxe_resolved_lvm_layout_file:-} ]] && jq -e --argjson number "$number" 'if (.groups? | type) == "array" then any(.groups[]; .pv.partitionNumber == $number) else .pv.partitionNumber == $number end' "$rootpxe_resolved_lvm_layout_file" >/dev/null 2>&1 && { kind=container; source_bytes=0; item_status=pending; item_message=''; }
        items=$(jq -c --arg key "d${disk_number}:p${number}" --arg label "$part" --arg kind "$kind" --arg fs "$fs" --arg status "$item_status" --arg message "$item_message" --argjson disk "$disk_number" --argjson number "$number" --argjson weight "$source_bytes" '. + [{key:$key,kind:$kind,diskIndex:$disk,partitionNumber:$number,label:$label,filesystem:$fs,weightBytes:$weight,status:$status,sequence:0} + (if ($message|length)>0 then {message:$message} else {} end)]' <<<"$items" 2>/dev/null) || return 0
        if [[ $kind == container && -n $capture_group && -r $capture_lv_facts ]]; then
            while IFS='|' read -r lv_name lv_uuid lv_path lv_size lv_fs extra; do
                # The pre-plan preparation window publishes this complete
                # five-field record atomically.  Never re-probe an LV here:
                # an inactive LV would otherwise silently disappear from an
                # immutable plan.
                [[ -n $lv_name && -n $lv_uuid && $lv_path == /dev/* && $lv_size =~ ^[1-9][0-9]*$ && -z $extra ]] || return 1
                case $lv_fs in ext2|ext3|ext4|xfs) kind=lv ;; swap) kind=swap; lv_size=0 ;; *) return 1 ;; esac
                parent_key="d${disk_number}:p${number}"
                items=$(jq -c --arg key "${parent_key}:lv:${lv_uuid}" --arg parent "$parent_key" --arg label "$lv_path" --arg fs "$lv_fs" --arg kind "$kind" --argjson disk "$disk_number" --argjson number "$number" --argjson weight "$lv_size" '. + [{key:$key,kind:$kind,diskIndex:$disk,partitionNumber:$number,label:$label,filesystem:$fs,weightBytes:$weight,parentKey:$parent,status:"pending",sequence:0}]' <<<"$items" 2>/dev/null) || return 0
            done <"$capture_lv_facts"
        elif [[ $kind == container && -r ${rootpxe_resolved_lvm_layout_file:-} ]]; then
            while IFS=$'\t' read -r lv_name lv_uuid lv_fs lv_size; do
                lv_size=${lv_size//$'\r'/}
                [[ $lv_size =~ ^[1-9][0-9]*$ && -n $lv_uuid ]] || continue
                case $lv_fs in ext2|ext3|ext4|xfs) kind=lv ;; swap) kind=swap; lv_size=0 ;; *) continue ;; esac
                parent_key="d${disk_number}:p${number}"; lv_path="/dev/$(jq -r --argjson number "$number" 'if (.groups? | type) == "array" then (.groups[] | select(.pv.partitionNumber == $number) | .vg.name) else .vg.name end' "$rootpxe_resolved_lvm_layout_file" 2>/dev/null)/$lv_name"
                items=$(jq -c --arg key "${parent_key}:lv:${lv_uuid}" --arg parent "$parent_key" --arg label "$lv_path" --arg fs "$lv_fs" --arg kind "$kind" --argjson disk "$disk_number" --argjson number "$number" --argjson weight "$lv_size" '. + [{key:$key,kind:$kind,diskIndex:$disk,partitionNumber:$number,label:$label,filesystem:$fs,weightBytes:$weight,parentKey:$parent,status:"pending",sequence:0}]' <<<"$items" 2>/dev/null) || return 0
            done < <(jq -r --argjson number "$number" 'if (.groups? | type) == "array" then (.groups[] | select(.pv.partitionNumber == $number) | .volumes[]) else .volumes[] end | [.name,.uuid,.fs,(.originalBytes // .resolvedBytes)] | @tsv' "$rootpxe_resolved_lvm_layout_file" 2>/dev/null)
        fi
    done
    [[ $items != '[]' ]] || return 0
    plan="${taskid:-task}-${progress_attempt}-${RANDOM}"; tmp=/tmp/pxeos.partition-progress.json.tmp
    jq -cn --arg plan "$plan" --argjson attempt "$progress_attempt" --argjson items "$items" '{version:2,planId:$plan,attempt:$attempt,fullPlan:true,items:$items}' >"$tmp" 2>/dev/null || return 0
    mv "$tmp" /tmp/pxeos.partition-progress.json >/dev/null 2>&1 || rm -f -- "$tmp"
    rootpxe_partition_progress_send_snapshot /tmp/pxeos.partition-progress.json
    return 0
)
rootpxe_partition_progress_plan_disks() (
    [[ ${rootpxe_partition_progress_enabled:-no} == yes ]] || return 0
    local disk part number source_bytes fs kind items='[]' disk_number=1 tmp plan item_status item_message
    command -v jq >/dev/null 2>&1 || return 0; [[ ${progress_attempt:-} =~ ^[1-9][0-9]*$ ]] || return 0
    for disk in "$@"; do
        getPartitions "$disk" || return 0
        for part in $parts; do
            getPartitionNumber "$part" || return 0; number=$part_number
            IFS='|' read -r source_bytes fs kind < <(rootpxe_partition_progress_source_metadata "$disk_number" "$number" "$part")
            [[ $kind == container ]] && source_bytes=0
            item_status=pending; item_message=''
            if [[ ${imgPartitionType:-all} != all && ${imgPartitionType:-} != "$number" ]]; then item_status=skipped; item_message='未选择此分区'
            elif [[ $kind == container ]]; then item_status=skipped; item_message='扩展分区容器'; fi
            items=$(jq -c --arg key "d${disk_number}:p${number}" --arg label "$part" --arg fs "$fs" --arg kind "$kind" --arg status "$item_status" --arg message "$item_message" --argjson disk "$disk_number" --argjson number "$number" --argjson weight "$source_bytes" '. + [{key:$key,kind:$kind,diskIndex:$disk,partitionNumber:$number,label:$label,filesystem:$fs,weightBytes:$weight,status:$status,sequence:0} + (if ($message|length)>0 then {message:$message} else {} end)]' <<<"$items" 2>/dev/null) || return 0
        done
        disk_number=$((disk_number+1))
    done
    [[ $items != '[]' ]] || return 0; plan="${taskid:-task}-${progress_attempt}-${RANDOM}"; tmp=/tmp/pxeos.partition-progress.json.tmp
    jq -cn --arg plan "$plan" --argjson attempt "$progress_attempt" --argjson items "$items" '{version:2,planId:$plan,attempt:$attempt,fullPlan:true,items:$items}' >"$tmp" 2>/dev/null || return 0
    mv "$tmp" /tmp/pxeos.partition-progress.json >/dev/null 2>&1 || rm -f -- "$tmp"
    rootpxe_partition_progress_send_snapshot /tmp/pxeos.partition-progress.json
    return 0
)
rootpxe_partition_progress_plan_whole_disk() (
    [[ ${rootpxe_partition_progress_enabled:-no} == yes ]] || return 0
    local disk="$1" disk_number="$2" bytes plan tmp
    command -v jq >/dev/null 2>&1 || return 0; [[ ${progress_attempt:-} =~ ^[1-9][0-9]*$ ]] || return 0
    bytes=$(blockdev --getsize64 "$disk" 2>/dev/null) || return 0; [[ $bytes =~ ^[1-9][0-9]*$ ]] || return 0
    plan="${taskid:-task}-${progress_attempt}-${RANDOM}"; tmp=/tmp/pxeos.partition-progress.json.tmp
    jq -cn --arg plan "$plan" --argjson attempt "$progress_attempt" --arg key "d${disk_number}:disk" --arg label "$disk" --argjson disk "$disk_number" --argjson weight "$bytes" '{version:2,planId:$plan,attempt:$attempt,fullPlan:true,items:[{key:$key,kind:"disk",diskIndex:$disk,label:$label,weightBytes:$weight,status:"pending",sequence:0}]}' >"$tmp" 2>/dev/null || return 0
    mv "$tmp" /tmp/pxeos.partition-progress.json >/dev/null 2>&1 || rm -f -- "$tmp"
    rootpxe_partition_progress_send_snapshot /tmp/pxeos.partition-progress.json
    return 0
)
rootpxe_partition_progress_swap_uuid_saved() {
    local uuid_file="$1" number="$2" uuid
    [[ -r $uuid_file && $number =~ ^[1-9][0-9]*$ ]] || return 1
    uuid=$(awk -v number="$number" '$1 == number { print $2; exit }' "$uuid_file" 2>/dev/null)
    [[ -n $uuid ]]
}
rootpxe_partition_progress_item() {
    local key="$1" status="$2" percent="${3:--}" message="${4:-}"
    [[ -n $key && $status =~ ^(pending|preparing|running|finalizing|completed|skipped|failed|cancelled)$ ]] || return 0
    [[ $percent == - || ( $percent =~ ^[0-9]{1,3}$ && $percent -le 100 ) ]] || return 0
    rootpxe_partition_progress_queue_event item "$key" "$status" "$percent" "$message"
    return 0
}
rootpxe_partition_progress_current_item() {
    [[ -n ${1:-} ]] || return 0
    rootpxe_progress_data_phase_begin
    rootpxe_partition_progress_queue_event current "$1" '' '' '' "${rootpxe_partclone_progress_run_id:-}" "${rootpxe_partclone_progress_generation:-}"
    return 0
}
rootpxe_partition_progress_clear_current_item() { rootpxe_partition_progress_queue_event clear; return 0; }
rootpxe_partition_progress_send_snapshot() {
    local snapshot="$1" max_time="${2:-8}" stage api_base payload
    [[ -r $snapshot ]] || return 0
    [[ $max_time =~ ^[1-9][0-9]*$ ]] || max_time=8
    (( max_time > 8 )) && max_time=8
    [[ ${taskid:-} =~ ^[1-9][0-9]*$ && ${task_token:-${execution_token:-}} =~ ^[A-Za-z0-9._~+/=-]{16,512}$ && -n ${mac:-} ]] || return 0
    payload=$(cat "$snapshot" 2>/dev/null) || return 0
    [[ -n $payload ]] || return 0
    stage=init
    if [[ ${type:-} == down ]]; then stage=${rootpxe_deploy_plan_stage:-init}; fi
    if rootpxe_progress_data_phase_active; then
        stage=capture; [[ ${type:-} =~ ^([Dd][Oo][Ww][Nn]|down)$ ]] && stage=restore
    fi
    api_base="${pxeapi:-${web:-}}"
    [[ -n $api_base ]] || return 0
    rootpxe_task_curl -ks --connect-timeout 3 --max-time "$max_time" --data-urlencode "taskid=$taskid" --data-urlencode "token=${task_token:-${execution_token:-}}" --data-urlencode "mac=$mac" --data-urlencode "progressProtocol=2" --data-urlencode "stage=$stage" --data-urlencode "snapshot=$payload" "${api_base}progress" >/dev/null 2>&1 || true
    return 0
}
rootpxe_partition_progress_flush() {
    local snapshot=/tmp/pxeos.partition-progress.json dir=/tmp/pxeos.partition-progress.events event key status percent message tmp started deadline now remaining milestone_timeout reserve=8 post_milestones=yes
    [[ -r $snapshot ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    # This final handoff happens after completeTasking reaped the reporter.  A
    # healthy link receives every item milestone.  When telemetry stalls, keep
    # a 15-second total foreground budget and reserve time for the final state;
    # remaining events are still merged locally, but do not delay imaging.
    started=$(date +%s 2>/dev/null || true)
    [[ $started =~ ^[0-9]+$ ]] && deadline=$((started + 15)) || deadline=
    if [[ -d $dir ]]; then
        for event in "$dir"/event-*.json; do
            [[ -f $event ]] || continue
            [[ $(jq -r '.event // ""' "$event" 2>/dev/null) == item ]] || { rm -f -- "$event"; continue; }
            key=$(jq -r '.key // ""' "$event" 2>/dev/null); status=$(jq -r '.status // ""' "$event" 2>/dev/null); percent=$(jq -c '.percent' "$event" 2>/dev/null); message=$(jq -r '.message // ""' "$event" 2>/dev/null)
            if [[ $post_milestones == yes && -n $deadline ]]; then
                now=$(date +%s 2>/dev/null || true)
                if [[ ! $now =~ ^[0-9]+$ ]] || (( now >= deadline )); then
                    post_milestones=no
                else
                    remaining=$((deadline - now))
                    if (( remaining <= reserve )); then
                        post_milestones=no
                    else
                        milestone_timeout=$((remaining - reserve))
                        (( milestone_timeout > 8 )) && milestone_timeout=8
                    fi
                fi
            fi
            tmp="${snapshot}.tmp"
            if jq -c --arg key "$key" --arg status "$status" --arg message "$message" --argjson percent "$percent" '(.items[] | select(.key==$key)) |= (.status=$status | .message=$message | (if $percent == null then del(.progress) else .progress=$percent end) | .sequence=(.sequence+1))' "$snapshot" >"$tmp" 2>/dev/null && mv "$tmp" "$snapshot"; then
                [[ $post_milestones == yes ]] && rootpxe_partition_progress_send_snapshot "$snapshot" "${milestone_timeout:-8}"
            else
                rm -f -- "$tmp"
            fi
            rm -f -- "$event"
        done
    fi
    if [[ -n $deadline ]]; then
        now=$(date +%s 2>/dev/null || true)
        if [[ $now =~ ^[0-9]+$ && $now -lt $deadline ]]; then
            remaining=$((deadline - now)); (( remaining > 8 )) && remaining=8
            rootpxe_partition_progress_send_snapshot "$snapshot" "$remaining"
        else
            # The foreground budget is exhausted.  Retain one short final
            # best-effort attempt without holding up completion any longer.
            rootpxe_partition_progress_send_snapshot "$snapshot" 1
        fi
    else
        rootpxe_partition_progress_send_snapshot "$snapshot"
    fi
    return 0
}
REG_LOCAL_MACHINE_XP="/ntfs/WINDOWS/system32/config/system"
# 1 to turn on massive debugging of partition table restoration
[[ -z $ismajordebug ]] && ismajordebug=0
rootpxe_kernel_key_allowed() {
    case "$1" in
        web|pxeapi|taskid|task_token|token|mac|type|img|imgpath|osid|imgType|imgPartitionType|imgFormat|PIGZ_COMP|storage|storageip|storage_server|storage_export|export_path|protocol|hostName|changeHostname|shutdown|pct|nombr|fdrive|mode|deployed|isdebug|ismajordebug|chkdsk|keymap|manual_token|manual_spki_pin|manual_arch|manual_platform) return 0 ;;
        *) return 1 ;;
    esac
}
rootpxe_import_kernel_args() {
    local item key value
    while IFS= read -r item; do
        [[ $item == *=* ]] || continue
        key=${item%%=*}; value=${item#*=}; value=${value//+_+/ }; value=${value//+__+/ }
        rootpxe_kernel_key_allowed "$key" || continue
        [[ $value != *$'\n'* && $value != *$'\r'* ]] || continue
        if [[ $key == task_token && -n ${rootpxe_deploy_retry_token:-} ]]; then
            continue
        fi
        printf -v "$key" '%s' "$value"
        export "$key"
    done < <(tr ' ' '\n' </proc/cmdline)
    if [[ -z ${task_token:-} ]]; then
        task_token=${rootpxe_deploy_retry_token:-${token:-}}
    fi
    export task_token
}
rootpxe_import_kernel_args

rootpxe_normalize_mac() {
    local value=${1//:/}; value=${value,,}
    [[ $value =~ ^[0-9a-f]{12}$ ]] || return 1
    printf '%s\n' "$value"
}
rootpxe_require_identity() {
    [[ ${taskid:-} =~ ^[1-9][0-9]*$ ]] || return 1
    macWinSafe=$(rootpxe_normalize_mac "${mac:-}") || return 1
    mac=$macWinSafe; export mac macWinSafe
}
rootpxe_require_task_context() {
    rootpxe_require_identity || return 1
    [[ ${task_token:-} =~ ^[A-Za-z0-9._~+/=-]{16,512}$ ]]
}

# Keep type/scope/format decisions identical to the management API.
rootpxe_validate_image_contract() {
    case "${imgType:-}" in n|N|dd|mps|mpa) ;; *) return 1 ;; esac
    case "${imgPartitionType:-}" in all|mbr|[1-9]|10) ;; *) return 1 ;; esac
    case "${imgType:-}" in n|N|dd) [[ ${imgPartitionType:-} == all ]] || return 1 ;; esac
    [[ ${imgFormat:-} == 0 || ${imgFormat:-} == 5 ]] || return 1
    return 0
}

# The checkin payload is untrusted.  Keep image-format acceptance in one
# runtime helper so restore code rejects an invalid value before allocating a
# FIFO or starting an image reader.
rootpxe_effective_img_format() {
    local format="${imgFormat:-}"
    [[ $format == 0 || $format == 5 ]] || return 1
    printf '%s\n' "$format"
}
rootpxe_validate_runtime_img_format() {
    local format
    format=$(rootpxe_effective_img_format) || return 1
    [[ $format == 0 || $format == 5 ]]
}

# Diagnostics may contain values from a task response or a helper's stderr.
# Replace values before anything reaches the console or callback transport.
rootpxe_task_log_release_pin() {
    local declaration rootpxe_task_owned_pin rootpxe_task_owned_identity
    declaration=$(declare -p rootpxe_task_log_state 2>/dev/null) || return 0
    [[ $declaration == 'declare -A '* ]] || return 0
    rootpxe_task_owned_pin=${rootpxe_task_log_state[pin]:-}
    rootpxe_task_owned_identity=${rootpxe_task_log_state[pin_identity]:-}
    [[ -n $rootpxe_task_owned_pin ]] || return 0
    rootpxe_log_pin_release "$rootpxe_task_owned_pin" "$rootpxe_task_owned_identity" || return 1
    unset 'rootpxe_task_log_state[pin]'
}

rootpxe_task_log_initialize() {
    local file identity rootpxe_task_new_pin=''
    # Associative state cannot arrive through the environment.  Definitions
    # have no startup IO; every task entry explicitly creates a fresh attempt.
    rootpxe_task_log_release_pin || printf '[WARN]  Task log: unavailable.\n' >&2
    unset rootpxe_task_log_state
    declare -gA rootpxe_task_log_state=()
    rootpxe_log_new_file pxeos-task.log || return 1
    file=$rootpxe_log_created_file
    identity=$rootpxe_log_created_identity
    exec {rootpxe_task_new_pin}<"$file" || return 1
    if ! rootpxe_log_pin_valid "$rootpxe_task_new_pin" "$identity" || ! rootpxe_log_pin_register "$rootpxe_task_new_pin" "$identity"; then
        exec {rootpxe_task_new_pin}<&- || true
        return 1
    fi
    rootpxe_task_log_state[file]="$file"
    rootpxe_task_log_state[identity]="$identity"
    rootpxe_task_log_state[directory_identity]=$rootpxe_log_created_directory_identity
    rootpxe_task_log_state[pin]=$rootpxe_task_new_pin
    rootpxe_task_log_state[pin_identity]=$identity
    rootpxe_task_log_valid || return 1
}

rootpxe_task_log_valid() {
    local declaration file identity
    declaration=$(declare -p rootpxe_task_log_state 2>/dev/null) || return 1
    [[ $declaration == 'declare -A '* ]] || return 1
    rootpxe_log_pin_valid "${rootpxe_task_log_state[pin]:-}" "${rootpxe_task_log_state[pin_identity]:-}" || return 1
    [[ ${rootpxe_task_log_state[pin_identity]} == "${rootpxe_task_log_state[identity]:-}" ]] || return 1
    file=${rootpxe_task_log_state[file]:-}
    [[ $file == /tmp/log/pxeos-task.log && -f $file && ! -L $file && -O $file ]] || return 1
    [[ $(rootpxe_log_directory) == /tmp/log ]] || return 1
    [[ $(LC_ALL=C stat -c '%d:%i:%a' -- /tmp/log) == "${rootpxe_task_log_state[directory_identity]:-}" ]] || return 1
    identity=$(LC_ALL=C stat -c '%d:%i:%a' -- "$file" 2>/dev/null) || return 1
    [[ $identity == "${rootpxe_task_log_state[identity]:-}" && $identity == *:600 ]]
}

rootpxe_task_log_path() {
    rootpxe_task_log_valid || return 1
    printf '%s\n' "${rootpxe_task_log_state[file]}"
}

rootpxe_task_log_ensure() {
    local declaration
    declaration=$(declare -p rootpxe_task_log_state 2>/dev/null) || declaration=''
    if [[ $declaration == 'declare -A '* && -n ${rootpxe_task_log_state[file]:-} ]]; then
        rootpxe_task_log_valid
    else
        rootpxe_task_log_initialize
    fi
}

rootpxe_task_log_append() {
    local -x LC_ALL=C
    local text="$*" file size marker='[TRUNCATED: earlier task diagnostics omitted]' entry_marker='[TRUNCATED: diagnostic exceeds 64 KiB]'
    rootpxe_task_log_ensure || return 1
    file=${rootpxe_task_log_state[file]}
    text=$(rootpxe_redact_diagnostic "$text") || return 1
    if (( ${#text} > 65000 )); then
        text=$(rootpxe_utf8_safe_prefix "$text" 65000) || return 1
        text+=$'\n'"$entry_marker"
    fi
    # Lock this log inode, not a sibling .lck.  Never wait behind a logger:
    # diagnostic contention must not backpressure an image collector.
    (
        flock -n -x 8 2>/dev/null || exit 1
        rootpxe_task_log_valid || exit 1
        [[ $(LC_ALL=C stat -L -c '%d:%i:%a' /proc/self/fd/8) == "${rootpxe_task_log_state[directory_identity]}" ]] || exit 1
        exec 9>>/proc/self/fd/8/pxeos-task.log || exit 1
        flock -n -x 9 2>/dev/null || exit 1
        [[ $(LC_ALL=C stat -L -c '%d:%i:%a' /proc/self/fd/9) == "${rootpxe_task_log_state[identity]}" ]] || exit 1
        size=$(wc -c </proc/self/fd/9) || exit 1
        if (( size + ${#text} + 1 > 4194304 )); then
            truncate -s 0 -- /proc/self/fd/9 || exit 1
            printf '%s\n' "$marker" >&9 || exit 1
        fi
        printf '%s\n' "$text" >&9
    ) 8</tmp/log 2>/dev/null || { rootpxe_task_log_state[unavailable]=yes; return 1; }
    unset 'rootpxe_task_log_state[unavailable]'
}

rootpxe_task_log_notice() {
    local path declaration
    declaration=$(declare -p rootpxe_task_log_state 2>/dev/null) || declaration=''
    if [[ $declaration == 'declare -A '* ]] && [[ ${rootpxe_task_log_state[unavailable]:-} != yes ]] && path=$(rootpxe_task_log_path); then
        printf '[INFO]  Task log: %s\n' "$path"
    else
        printf '[WARN]  Task log: unavailable.\n'
    fi
}

rootpxe_diagnostic_begin() {
    local name="$1"
    rootpxe_log_raw_file || return 1
    # Associative state is shell-owned, never exported or accepted as scalar.
    if [[ $(declare -p rootpxe_diagnostic_files 2>/dev/null) != 'declare -A '* ]]; then unset rootpxe_diagnostic_files; declare -gA rootpxe_diagnostic_files=(); fi
    rootpxe_diagnostic_files[$rootpxe_log_raw_path]="$name"
    rootpxe_log_new_file "$name" || printf '[WARN]  Diagnostic log: unavailable.\n' >&2
    return 0
}

rootpxe_diagnostic_call() {
    local name="$1" raw="$2" mode="$3" status target="${part:-${disk:-unknown}}"
    shift 3
    # Raw files are private parser buffers. Never parse a redacted/capped log.
    case $mode in
        internal) if "$@"; then status=0; else status=$?; fi ;;
        append) if "$@" >>"$raw" 2>&1; then status=0; else status=$?; fi ;;
        *) if "$@" >"$raw" 2>&1; then status=0; else status=$?; fi ;;
    esac
    [[ $target =~ ^[A-Za-z0-9_./:+-]+$ && ${#target} -le 200 ]] || target=unknown
    rootpxe_log_publish "$name" "$raw" "native:target=$target:exit=$status" yes || printf '[WARN]  Diagnostic log: unavailable.\n' >&2
    return "$status"
}

rootpxe_diagnostic_cleanup() {
    local file
    [[ $(declare -p rootpxe_diagnostic_files 2>/dev/null) == 'declare -A '* ]] || return 0
    for file in "${!rootpxe_diagnostic_files[@]}"; do
        [[ $file == /tmp/log/.raw.* || $file == /tmp/rootpxe-diagnostic.* ]] || continue
        [[ -f $file && ! -L $file && -O $file ]] && rm -f -- "$file"
    done
    unset rootpxe_diagnostic_files
}

rootpxe_task_log_stream() {
    local -x LC_ALL=C
    local label="$1" target="$2" retained=''
    # Approved native mutation output only.  Drain even after the byte cap or
    # sink failure; argv/stdin/query/image data never enter this helper.
    retained=$(rootpxe_log_diagnostic_stream) || return 1
    retained=$(rootpxe_utf8_safe_tail "$retained" 64000) || return 1
    rootpxe_task_log_append "OP=$label TARGET=$target"$'\n'"$retained"
}

rootpxe_run_logged_mutation() {
    local rootpxe_mutation_label="$1" rootpxe_mutation_target="$2" rootpxe_mutation_status=0 rootpxe_mutation_log_status=0 rootpxe_mutation_raw='' rootpxe_mutation_identity='' rootpxe_mutation_text='' rootpxe_mutation_file='' rootpxe_mutation_attempt='' rootpxe_mutation_dir='' rootpxe_mutation_pin='' rootpxe_mutation_owner_pin='' rootpxe_mutation_same=no
    shift 2
    if rootpxe_lvm_command_valid "${1:-}"; then set -- rootpxe_lvm_native "$@"; fi
    [[ $rootpxe_mutation_label =~ ^[a-z][a-z0-9_-]{0,63}$ ]] || rootpxe_mutation_label=native_operation
    [[ $rootpxe_mutation_target =~ ^[A-Za-z0-9_/.:+-]+$ && ${#rootpxe_mutation_target} -le 256 ]] || rootpxe_mutation_target=invalid_target
    rootpxe_task_log_ensure || true
    if rootpxe_task_log_valid; then
        rootpxe_mutation_file=${rootpxe_task_log_state[file]}
        rootpxe_mutation_attempt=${rootpxe_task_log_state[identity]}
        rootpxe_mutation_dir=${rootpxe_task_log_state[directory_identity]}
        rootpxe_mutation_pin=${rootpxe_task_log_state[pin]}
        # Keep the original attempt inode alive even if a same-shell native
        # mock/helper initializes multiple newer attempts before returning.
        if exec {rootpxe_mutation_owner_pin}<"$rootpxe_mutation_file"; then
            if ! rootpxe_log_pin_valid "$rootpxe_mutation_owner_pin" "$rootpxe_mutation_attempt" || ! rootpxe_log_pin_register "$rootpxe_mutation_owner_pin" "$rootpxe_mutation_attempt"; then
                exec {rootpxe_mutation_owner_pin}<&- || true
                rootpxe_mutation_owner_pin=''; rootpxe_mutation_log_status=1
            fi
        else rootpxe_mutation_log_status=1; fi
    else rootpxe_mutation_log_status=1; fi
    if rootpxe_log_raw_file; then
        rootpxe_mutation_raw=$rootpxe_log_raw_path
        rootpxe_mutation_identity=$(stat -c '%d:%i:%a' -- "$rootpxe_mutation_raw") || rootpxe_mutation_identity=''
    fi
    if [[ -n $rootpxe_mutation_identity ]]; then
        if "$@" >"$rootpxe_mutation_raw" 2>&1; then rootpxe_mutation_status=0; else rootpxe_mutation_status=$?; fi
        rootpxe_mutation_text=$(rootpxe_log_snapshot "$rootpxe_mutation_raw") || rootpxe_mutation_log_status=1
        rootpxe_log_raw_cleanup "$rootpxe_mutation_raw" "$rootpxe_mutation_identity" || rootpxe_mutation_log_status=1
    else
        rootpxe_mutation_log_status=1
        if "$@" >/dev/null 2>&1; then rootpxe_mutation_status=0; else rootpxe_mutation_status=$?; fi
    fi
    if [[ $(declare -p rootpxe_task_log_state 2>/dev/null) == 'declare -A '* && -n $rootpxe_mutation_attempt && ${rootpxe_task_log_state[file]:-} == "$rootpxe_mutation_file" && ${rootpxe_task_log_state[identity]:-} == "$rootpxe_mutation_attempt" && ${rootpxe_task_log_state[directory_identity]:-} == "$rootpxe_mutation_dir" && ${rootpxe_task_log_state[pin]:-} == "$rootpxe_mutation_pin" ]]; then rootpxe_mutation_same=yes; fi
    if [[ $rootpxe_mutation_same == yes ]]; then
        rootpxe_task_log_append "OP=$rootpxe_mutation_label TARGET=$rootpxe_mutation_target EXIT=$rootpxe_mutation_status"$'\n'"$rootpxe_mutation_text" || rootpxe_mutation_log_status=1
    else rootpxe_mutation_log_status=1; fi
    if [[ -n $rootpxe_mutation_owner_pin ]]; then rootpxe_log_pin_release "$rootpxe_mutation_owner_pin" "$rootpxe_mutation_attempt" || rootpxe_mutation_log_status=1; fi
    if [[ $rootpxe_mutation_same == yes && $rootpxe_mutation_log_status != 0 ]]; then rootpxe_task_log_state[unavailable]=yes; fi
    [[ $rootpxe_mutation_log_status == 0 ]] || printf '[WARN]  Task log: unavailable.\n' >&2
    return "$rootpxe_mutation_status"
}


rootpxe_task_console_failure() {
    # Arguments remain (level, raw diagnostic); optional $3 is display-only.
    # It must never replace the raw log or any callback diagnostic.
    local level="$1" text="$2" display_text="${3:-$2}" summary code='' log_status=0
    text=$(rootpxe_redact_diagnostic "$text")
    display_text=$(rootpxe_redact_diagnostic "$display_text")
    # Existing callers use both actual and escaped diagnostic newlines.
    # Do not printf %b arbitrary diagnostic data (other escapes stay inert).
    text=${text//\\n/$'\n'}
    display_text=${display_text//\\n/$'\n'}
    summary=${text%%$'\n'*}
    summary=$(LC_ALL=C printf '%s' "$summary" | tr '\000-\037\177' ' ')
    summary=$(rootpxe_utf8_safe_prefix "$summary" 160)
    [[ $text =~ (^|[[:space:]])CODE=([A-Z0-9_]+) ]] && code=${BASH_REMATCH[2]}
    [[ -z $code || $summary != *"CODE=$code"* ]] || summary=${summary//"CODE=$code"/}
    if declare -F rootpxe_console_summary >/dev/null 2>&1; then
        summary=$(rootpxe_console_summary "$display_text")
    else
        summary='Operation failed; check task log'
    fi
    if [[ $level == WARN && $summary == *'Operation failed; check task log' ]]; then
        summary='Warning; check task log'
    fi
    rootpxe_task_log_append "$text" || log_status=1
    rootpxe_task_log_append "LEVEL=$level CODE=${code:-unspecified} SUMMARY=$summary" || log_status=1
    # A later successful summary append does not make a lost detail complete.
    (( log_status == 0 )) || rootpxe_task_log_state[unavailable]=yes
    printf '\n'
    rootpxe_console_message "$level" "$summary"
    rootpxe_task_log_notice
}

rootpxe_redact_diagnostic() {
    local text="$*" name value
    for name in task_token token execution_token smb_password smb_username smb_domain storage_password password credential; do
        value="${!name:-}"
        [[ -n $value ]] && text="${text//"$value"/[REDACTED]}"
    done
    text=$(printf '%s' "$text" | sed -E \
        -e "s/((['\"]?)[[:alnum:]_.-]*(cloudInitVendorData|cloud_init_vendor_data|unattendXml)[[:alnum:]_.-]*\\2[[:space:]]*[:=][[:space:]]*)\"([^\"\\\\]|\\\\.)*(\\\\)?$/\\1\"[REDACTED: incomplete quoted field]\"/Ig" \
        -e "s/((['\"]?)[[:alnum:]_.-]*(cloudInitVendorData|cloud_init_vendor_data|unattendXml)[[:alnum:]_.-]*\\2[[:space:]]*[:=][[:space:]]*)'[^']*$/\\1'[REDACTED: incomplete quoted field]'/Ig" \
        -e 's/(^|[[:space:],{?&])("?[[:alnum:]_.-]*(token|password|credential|secret|unattendXml|cloudInitUserData|cloudInitMetaData|cloudInitNetworkConfig|cloudInitVendorData|cloud_init_vendor_data)[[:alnum:]_.-]*"?[[:space:]]*[:=][[:space:]]*)"(\\.|[^"\\])*"/\1\2"[REDACTED]"/Ig' \
        -e "s/(^|[[:space:],{?&])('[[:alnum:]_.-]*(token|password|credential|secret|unattendXml|cloudInitUserData|cloudInitMetaData|cloudInitNetworkConfig|cloudInitVendorData|cloud_init_vendor_data)[[:alnum:]_.-]*'|[[:alnum:]_.-]*(token|password|credential|secret|unattendXml|cloudInitUserData|cloudInitMetaData|cloudInitNetworkConfig|cloudInitVendorData|cloud_init_vendor_data)[[:alnum:]_.-]*)([[:space:]]*[:=][[:space:]]*)'([^']*)'/\\1\\2\\5'[REDACTED]'/Ig" \
        -e 's/(^|[[:space:],{?&])([[:alnum:]_.-]*(token|password|credential|secret|unattendXml|cloudInitUserData|cloudInitMetaData|cloudInitNetworkConfig|cloudInitVendorData|cloud_init_vendor_data)[[:alnum:]_.-]*[[:space:]]*=[[:space:]]*)[^[:space:],&]+/\1\2[REDACTED]/Ig' \
        -e 's@/tmp/rootpxe-(cloud-(init|meta|network|vendor)|deployment-initialization)\.[[:alnum:]]{6}@[REDACTED]@g')
    # Normalize only after redaction: a quoted JSON secret may itself contain
    # literal newline escapes.  Legacy complete argv has a dedicated label;
    # remove that line, not unlabelled native failure details.
    text=${text//\\n/$'\n'}
    text=$(printf '%s' "$text" | sed '/^[[:space:]]*Args Passed:/d')
    printf '%s\n' "$text"
}

# Return at most $2 bytes of a valid UTF-8 input without ending inside a code
# point.  PXEOS can run with LC_ALL=C (for example dosfstools diagnostics), so
# use byte indexing and inspect the terminal UTF-8 sequence directly instead
# of relying on a UTF-8 locale or an optional converter.
rootpxe_utf8_safe_prefix() {
    local LC_ALL=C text="$1" maximum="$2" prefix byte lead continuation=0 index need=0
    [[ $maximum =~ ^[0-9]+$ ]] || return 1
    prefix=${text:0:maximum}
    index=$((${#prefix} - 1))
    while (( index >= 0 )); do
        byte=$(printf '%d' "'${prefix:index:1}")
        [[ $byte -ge 128 && $byte -le 191 ]] || break
        continuation=$((continuation + 1)); index=$((index - 1))
    done
    (( index >= 0 )) || { printf '%s' ''; return 0; }
    lead=$(printf '%d' "'${prefix:index:1}")
    case $lead in
        [0-9]|[1-9][0-9]|1[01][0-9]|12[0-7]) need=0 ;;
        19[2-9]|2[0-1][0-9]|22[0-3]) need=1 ;;
        22[4-9]|23[0-9]) need=2 ;;
        24[0-4]) need=3 ;;
        *) prefix=${prefix:0:index}; printf '%s' "$prefix"; return 0 ;;
    esac
    if (( continuation != need )); then prefix=${prefix:0:index}; fi
    printf '%s' "$prefix"
}

# The newest native diagnostic is usually the useful failure.  Use byte
# indexing and discard leading continuation bytes when keeping its tail.
rootpxe_utf8_safe_tail() {
    local LC_ALL=C text="$1" maximum="$2" tail byte
    [[ $maximum =~ ^[0-9]+$ ]] || return 1
    (( maximum > 0 )) || return 0
    if (( ${#text} > maximum )); then tail=${text: -maximum}; else tail=$text; fi
    while [[ -n $tail ]]; do
        byte=$(printf '%d' "'${tail:0:1}")
        [[ $byte -ge 128 && $byte -le 191 ]] || break
        tail=${tail:1}
    done
    printf '%s' "$tail"
}

# The service accepts at most 256 KiB of UTF-8 message text.  Retain a bounded
# redacted diagnostic in the private task log and explicitly mark a shortened
# callback; local retention is not a promise of a complete original payload.
rootpxe_bound_callback_message() {
    local message marker path bytes limit=262144 keep
    message=$(rootpxe_redact_diagnostic "$*")
    bytes=$(LC_ALL=C printf '%s' "$message" | wc -c) || return 1
    if [[ $bytes -le $limit ]]; then
        printf '%s\n' "$message"
        return 0
    fi
    if rootpxe_task_log_append "$message" && path=$(rootpxe_task_log_path); then
        marker=" [TRUNCATED: Task log: $path]"
    else
        marker=' [TRUNCATED: Task log unavailable]'
    fi
    keep=$((limit - $(LC_ALL=C printf '%s' "$marker" | wc -c) - 1))
    message=$(rootpxe_utf8_safe_prefix "$message" "$keep") || return 1
    while :; do
        bytes=$(LC_ALL=C printf '%s%s' "$message" "$marker" | wc -c) || return 1
        [[ $bytes -le $limit ]] && break
        keep=$(( $(LC_ALL=C printf '%s' "$message" | wc -c) - 1024 ))
        (( keep > 0 )) || { message=""; break; }
        message=$(rootpxe_utf8_safe_prefix "$message" "$keep") || return 1
    done
    printf '%s%s\n' "$message" "$marker"
}

rootpxe_disk_has_lvm_pv() {
    local disk="$1" candidate
    getPartitions "$disk"
    for candidate in ${parts:-}; do
        [[ $(blkid -s TYPE -o value "$candidate" 2>/dev/null) == LVM2_member ]] && return 0
    done
    return 1
}

# Fixed partition images cannot encode a safe per-LV restore plan.  Their
# capture inventory is therefore a required, immutable negative proof.  A
# missing historical sidecar fails before disk permit/write; dd remains the
# explicit raw whole-disk exception and never calls this helper.
rootpxe_safe_relative_path() {
    local value=${1#/} segment
    local -a _rootpxe_parts=()
    [[ $value != *[[:cntrl:]]* ]] || return 1
    [[ -n $value && $value != */ && $value != *\\* && $value != *//* ]] || return 1
    IFS=/ read -r -a _rootpxe_parts <<< "$value"
    for segment in "${_rootpxe_parts[@]}"; do
        [[ -n $segment && $segment != . && $segment != .. && ${segment,,} != .rootpxe-imports && ${segment,,} != .imports && $segment != *$'\n'* && $segment != *$'\r'* ]] || return 1
    done
    printf '%s\n' "$value"
}
rootpxe_validate_smb_export() {
    local export_path="$1" segment
    # SMB exportPath is a relative share[/subdir...] path. Keep it intact so
    # mount.cifs can append the intended subdirectory directly to the UNC.
    [[ -n $export_path && $export_path != /* && $export_path != */ && $export_path != *//* ]] || return 1
    [[ $export_path != *[[:space:]]* && $export_path != *[[:cntrl:]]* ]] || return 1
    [[ $export_path != *\\* && $export_path != *:* && $export_path != *'"'* && $export_path != *"'"* && $export_path != *'`'* && $export_path != *'$'* && $export_path != *';'* && $export_path != *'&'* && $export_path != *'|'* && $export_path != *'<'* && $export_path != *'>'* && $export_path != *'('* && $export_path != *')'* && $export_path != *'{'* && $export_path != *'}'* && $export_path != *'['* && $export_path != *']'* && $export_path != *'*'* && $export_path != *'?'* && $export_path != *'!'* ]] || return 1
    IFS=/ read -r -a _rootpxe_smb_segments <<< "$export_path"
    for segment in "${_rootpxe_smb_segments[@]}"; do
        [[ -n $segment && $segment != . && $segment != .. ]] || return 1
    done
    printf '%s\n' "$export_path"
}

# LVM is deliberately narrow.  It is not a fallback for arbitrary device
# mapper stacks: only one target-disk PV, one VG and linear LVs can be made
# reproducible from a per-LV image.  Keep the facts in root-only temporary
# files so an unsupported topology fails before the caller asks for a write
# permit or starts capture.
rootpxe_lvm_trim() { sed 's/^[[:space:]]*//;s/[[:space:]]*$//' <<<"$1"; }
rootpxe_lvm_safe_identifier() { [[ $1 =~ ^[A-Za-z0-9._:+-]{1,160}$ ]]; }
rootpxe_lvm_storage_identifier() { [[ $1 =~ ^[A-Za-z0-9._+-]{1,160}$ ]]; }
rootpxe_lvm_storage_filename() { [[ $1 =~ ^[A-Za-z0-9._+-]{1,255}$ ]]; }
# LVM passes VG/LV names as positional operands.  Keep their grammar separate
# from UUIDs and artifact names so a captured name can never be parsed as an
# option or an internal LVM implementation name.
rootpxe_lvm_validate_vg_name() {
    [[ $1 =~ ^[A-Za-z0-9+_.][A-Za-z0-9+_.-]{0,126}$ && $1 != . && $1 != .. ]]
}
rootpxe_lvm_validate_lv_name() {
    [[ $1 =~ ^[A-Za-z0-9+_.][A-Za-z0-9+_.-]{0,126}$ && $1 != . && $1 != .. ]] || return 1
    case $1 in
        snapshot*|pvmove*|*_cdata*|*_cmeta*|*_corig*|*_cpool*|*_cvol*|*_wcorig*|*_mimage*|*_mlog*|*_rimage*|*_rmeta*|*_tdata*|*_tmeta*|*_vdata*|*_imeta*|*_iorig*|*_pmspare*|*_vorigin*) return 1 ;;
    esac
}
rootpxe_lvm_validate_mapper_name() {
    local vg_name="$1" lv_name="$2" escaped_vg escaped_lv
    rootpxe_lvm_validate_vg_name "$vg_name" && rootpxe_lvm_validate_lv_name "$lv_name" || return 1
    escaped_vg=${vg_name//-/--}; escaped_lv=${lv_name//-/--}
    (( ${#escaped_vg} + 1 + ${#escaped_lv} <= 127 ))
}
rootpxe_lvm_pv_sidecar_binds_uuid() {
    local file="$1" wanted="$2"
    [[ -r $file ]] || return 1
    # pvdisplay -m emits one `PV UUID <id>` fact.  Do not accept a UUID merely
    # mentioned by an arbitrary comment or another field in the sidecar.
    awk -v wanted="$wanted" '
      /^[[:space:]]*#/ { next }
      $1 == "PV" && $2 == "UUID" { if (NF != 3 || seen++) bad=1; else value=$3 }
      END { exit(!bad && seen == 1 && value == wanted ? 0 : 1) }
    ' "$file"
}
# Keep the LVM report parser bound to the packaged jq executable.  Tests may
# replace this helper after sourcing the library, but an inherited shell
# function or an environment-provided executable name must not change the
# production parser.
rootpxe_lvm_json_jq() { command jq "$@"; }
rootpxe_lvm_partition_path() {
    local disk="$1" number="$2"
    [[ $number =~ ^[1-9][0-9]*$ ]] || return 1
    [[ $disk == *[0-9] ]] && printf '%sp%s\n' "$disk" "$number" || printf '%s%s\n' "$disk" "$number"
}
rootpxe_lvm_cleanup_capture_stage() {
    local stage="${rootpxe_lvm_capture_stage:-}" parent="${rootpxe_lvm_capture_stage_parent:-}"
    # The manifest is tiny and belongs in /tmp.  Payload staging must instead
    # live under the configured image backend (SMB/NFS/local image_path), not
    # PXEOS's small tmpfs.  Remove only the exact mktemp directory we created.
    if [[ -n $parent && $stage == "$parent"/.rootpxe-lvm-groups.* && $stage =~ /\.rootpxe-lvm-groups\.[A-Za-z0-9]+$ && -d $stage ]]; then
        rm -rf -- "$stage"
    fi
    unset rootpxe_lvm_capture_stage rootpxe_lvm_capture_stage_parent
}
rootpxe_lvm_cleanup_capture_groups() {
    local dir="${rootpxe_lvm_groups_dir:-}" item
    rootpxe_lvm_cleanup_capture_stage
    if [[ $dir =~ ^/tmp/rootpxe-lvm-groups\.[A-Za-z0-9]+$ && -d $dir ]]; then
        for item in "$dir"/*; do [[ -e $item ]] && rm -f -- "$item"; done
        rmdir "$dir" 2>/dev/null || true
    fi
    unset rootpxe_lvm_group_dispatch rootpxe_lvm_groups_dir rootpxe_lvm_groups_file rootpxe_lvm_group_count rootpxe_lvm_group_pv_path rootpxe_lvm_capture_fragment_path rootpxe_lvm_captured
}
rootpxe_lvm_is_pv_partition() {
    local part="$1" number
    [[ ${rootpxe_lvm_active:-no} == yes ]] || return 1
    getPartitionNumber "$part"; number=$part_number
    if [[ ${rootpxe_lvm_group_dispatch:-no} == yes && -r ${rootpxe_lvm_groups_file:-} ]]; then
        awk -F'|' -v wanted="$number" '$1 == wanted { found++ } END { exit(found == 1 ? 0 : 1) }' "$rootpxe_lvm_groups_file"
        return
    fi
    [[ $number == "${rootpxe_lvm_pv_number:-}" ]]
}
rootpxe_lvm_reset_capture_facts() {
    rm -f -- "${rootpxe_lvm_facts_file:-}" "${rootpxe_lvm_lv_facts_file:-}"
    # A multi-group dispatcher owns its private manifest until it has either
    # published the combined schema or reported the group-specific failure.
    # Do not erase it while resetting one internal single-group executor.
    [[ ${rootpxe_lvm_group_dispatch:-no} == yes ]] || rootpxe_lvm_cleanup_capture_groups
    unset rootpxe_lvm_active rootpxe_lvm_captured rootpxe_lvm_facts_file rootpxe_lvm_lv_facts_file rootpxe_lvm_pv_path rootpxe_lvm_pv_number rootpxe_lvm_pv_uuid rootpxe_lvm_vg_name rootpxe_lvm_vg_uuid rootpxe_lvm_pv_bytes rootpxe_lvm_pe_start_bytes rootpxe_lvm_vg_extent_bytes rootpxe_lvm_vg_free_bytes
}
rootpxe_lvm_remove_probe_files() { rm -f -- "$@"; }
rootpxe_lvm_normalize_private_swap_artifacts() {
    local plans="$1" normalized
    [[ -r $plans ]] || return 1
    normalized=$(mktemp "${plans}.swap.XXXXXX") || return 1
    rootpxe_lvm_json_jq '
      .groups |= map(.volumes |= map(
        if .fs == "swap" and ((has("artifact") | not) or .artifact == null)
        then .artifact = "" else . end))
    ' "$plans" >"$normalized" && mv "$normalized" "$plans" || { rm -f -- "$normalized"; return 1; }
}
rootpxe_lvm_capture_lv_facts_prepared() {
    local facts="$1"
    [[ -r $facts ]] || return 1
    awk -F'|' 'NF == 5 && $1 != "" && $2 != "" && $3 ~ /^\/dev\// && $4 ~ /^[1-9][0-9]*$/ && $5 ~ /^(ext2|ext3|ext4|xfs|swap)$/ { found=1; next } { bad=1 } END { exit(found && !bad ? 0 : 1) }' "$facts" 2>/dev/null
}
rootpxe_lvm_validate_capture_artifact_names() {
    local facts="$1" part="$2"
    [[ $part =~ ^[1-9][0-9]*$ && -r $facts ]] || return 1
    LC_ALL=C awk -F'|' -v part="$part" '
      (NF == 4 || NF == 5) && $1 ~ /^[A-Za-z0-9+_.][A-Za-z0-9+_.-]{0,159}$/ && $1 != "." && $1 != ".." && $2 != "" && $3 ~ /^\/dev\// && $4 ~ /^[1-9][0-9]*$/ {
        if (NF == 5 && $5 == "swap") { found=1; next }
        if (NF == 5 && $5 !~ /^(ext2|ext3|ext4|xfs)$/) bad=1
        key=tolower("d1p" part ".lvm.lv." $1 ".img")
        if (seen[key]++) bad=1
        found=1
        next
      }
      { bad=1 }
      END { exit(found && !bad ? 0 : 1) }
    ' "$facts"
}
rootpxe_lvm_capture_report() {
    local output="$1" diagnostic rc
    shift
    diagnostic=$(mktemp /tmp/rootpxe-lvm-report.XXXXXX) || return 1
    chmod 600 "$diagnostic" || { rm -f -- "$diagnostic"; return 1; }
    LC_ALL=C rootpxe_lvm_native "$@" >"$output" 2>"$diagnostic"; rc=$?
    [[ ! -s $diagnostic ]] || rc=1
    rm -f -- "$diagnostic"
    return "$rc"
}
# Return 0 for no LVM or for the only supported topology; return non-zero for
# any LVM that cannot be captured safely.  The caller distinguishes this from
# ordinary non-LVM images via rootpxe_lvm_active.
rootpxe_lvm_capture_preflight_single() {
    local disk="$1" image_path="$2" target_parts="" group_pv="${rootpxe_lvm_group_pv_path:-}" pv_path pv_uuid vg_name vg_uuid pe_start count=0 all_count=0 pvs_json vgs_json lvs_json pvs_rows vgs_rows lvs_rows vg_row="" vg_count=0
    local -A seen_lv_names=() seen_lv_uuid=() seen_lv_identity=()
    rootpxe_lvm_reset_capture_facts
    command -v pvs >/dev/null 2>&1 || return 1
    command -v vgs >/dev/null 2>&1 || return 1
    command -v lvs >/dev/null 2>&1 || return 1
    getPartitions "$disk"
    for pv_path in $parts; do
        case "$(blkid -s TYPE -o value "$pv_path" 2>/dev/null | tr -d '\r\n')" in crypto_LUKS|linux_raid_member) rootpxe_lvm_reset_capture_facts; return 1;; esac
        target_parts+="|$pv_path|"
    done
    [[ -n $target_parts ]] || return 1
    rootpxe_lvm_facts_file=$(mktemp /tmp/rootpxe-lvm-pv.XXXXXX) || return 1
    rootpxe_lvm_lv_facts_file=$(mktemp /tmp/rootpxe-lvm-lv.XXXXXX) || { rm -f "$rootpxe_lvm_facts_file"; return 1; }
    pvs_json=$(mktemp /tmp/rootpxe-lvm-pvs.XXXXXX) || { rootpxe_lvm_reset_capture_facts; return 1; }
    vgs_json=$(mktemp /tmp/rootpxe-lvm-vgs.XXXXXX) || { rootpxe_lvm_remove_probe_files "$pvs_json"; rootpxe_lvm_reset_capture_facts; return 1; }
    lvs_json=$(mktemp /tmp/rootpxe-lvm-lvs.XXXXXX) || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json"; rootpxe_lvm_reset_capture_facts; return 1; }
    pvs_rows=$(mktemp /tmp/rootpxe-lvm-pvrows.XXXXXX) || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json"; rootpxe_lvm_reset_capture_facts; return 1; }
    vgs_rows=$(mktemp /tmp/rootpxe-lvm-vgrows.XXXXXX) || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    lvs_rows=$(mktemp /tmp/rootpxe-lvm-lvrows.XXXXXX) || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    chmod 600 "$rootpxe_lvm_facts_file" "$rootpxe_lvm_lv_facts_file" "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows" || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    # `pvs` exits successfully with no rows on an ordinary non-LVM disk.  It
    # is not a topology failure: let the target-PV count below record the
    # explicit non-LVM state instead of pausing every normal n capture.
    if ! rootpxe_lvm_capture_report "$pvs_json" pvs --reportformat json --units b --nosuffix -o pv_name,pv_uuid,vg_name,vg_uuid,pv_size,pe_start || ! rootpxe_lvm_json_jq -e '
      (.report|type == "array" and length == 1 and (.[0]|type == "object") and ((.[0].pv? // [])|type == "array") and all((.[0].pv? // [])[]; type == "object" and (.pv_name|type == "string") and (.pv_uuid|type == "string") and (.vg_name|type == "string") and (.vg_uuid|type == "string") and (.pv_size|type == "string") and (.pe_start|type == "string" and test("^[0-9]+$"))))' "$pvs_json" >/dev/null; then
        rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1
    fi
    rootpxe_lvm_json_jq -r '.report[0].pv[] | [.pv_name,.pv_uuid,.vg_name,.vg_uuid,.pv_size,.pe_start] | @tsv' "$pvs_json" >"$pvs_rows" || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    while IFS=$'\t' read -r pv_path pv_uuid vg_name vg_uuid pv_size pe_start; do
        pv_path=$(rootpxe_lvm_trim "$pv_path"); pv_uuid=$(rootpxe_lvm_trim "$pv_uuid"); vg_name=$(rootpxe_lvm_trim "$vg_name"); vg_uuid=$(rootpxe_lvm_trim "$vg_uuid"); pv_size=$(rootpxe_lvm_trim "$pv_size"); pe_start=$(rootpxe_lvm_trim "$pe_start")
        [[ -n $pv_path ]] || continue
        if [[ $target_parts == *"|$pv_path|"* && ( -z $group_pv || $pv_path == "$group_pv" ) ]]; then
            count=$((count + 1)); printf '%s|%s|%s|%s|%s|%s\n' "$pv_path" "$pv_uuid" "$vg_name" "$vg_uuid" "$pv_size" "$pe_start" >>"$rootpxe_lvm_facts_file"
        fi
    done <"$pvs_rows"
    # No target PV is a normal image.  Do not create an empty LVM extension.
    if [[ $count -eq 0 ]]; then rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; rootpxe_lvm_active=no; export rootpxe_lvm_active; return 0; fi
    [[ $count -eq 1 ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    IFS='|' read -r rootpxe_lvm_pv_path rootpxe_lvm_pv_uuid rootpxe_lvm_vg_name rootpxe_lvm_vg_uuid pv_size pe_start <"$rootpxe_lvm_facts_file"
    rootpxe_lvm_pv_path=$(rootpxe_lvm_trim "$rootpxe_lvm_pv_path"); rootpxe_lvm_pv_uuid=$(rootpxe_lvm_trim "$rootpxe_lvm_pv_uuid"); rootpxe_lvm_vg_name=$(rootpxe_lvm_trim "$rootpxe_lvm_vg_name"); rootpxe_lvm_vg_uuid=$(rootpxe_lvm_trim "$rootpxe_lvm_vg_uuid"); pe_start=$(rootpxe_lvm_trim "$pe_start")
    rootpxe_lvm_safe_identifier "$rootpxe_lvm_pv_uuid" && rootpxe_lvm_validate_vg_name "$rootpxe_lvm_vg_name" && rootpxe_lvm_safe_identifier "$rootpxe_lvm_vg_uuid" || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    getPartitionNumber "$rootpxe_lvm_pv_path"; rootpxe_lvm_pv_number=$part_number
    rootpxe_lvm_pv_bytes=$(blockdev --getsize64 "$rootpxe_lvm_pv_path" 2>/dev/null) || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    [[ $rootpxe_lvm_pv_bytes =~ ^[1-9][0-9]*$ && $pe_start =~ ^[0-9]+$ ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    rootpxe_lvm_pe_start_bytes=$pe_start
    while IFS=$'\t' read -r pv_path pv_uuid vg_name vg_uuid pv_size pe_start; do
        pv_path=$(rootpxe_lvm_trim "$pv_path"); vg_uuid=$(rootpxe_lvm_trim "$vg_uuid")
        [[ $vg_uuid == "$rootpxe_lvm_vg_uuid" ]] && all_count=$((all_count + 1)) && [[ $pv_path == "$rootpxe_lvm_pv_path" ]] || true
    done <"$pvs_rows"
    [[ $all_count -eq 1 ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    if ! rootpxe_lvm_capture_report "$vgs_json" vgs --reportformat json --units b --nosuffix -o vg_name,vg_uuid,vg_extent_size,vg_free || ! rootpxe_lvm_json_jq -e '(.report|type == "array" and length == 1 and ((.[0].vg? // [])|type == "array") and all((.[0].vg? // [])[]; (.vg_name|type == "string") and (.vg_uuid|type == "string") and (.vg_extent_size|type == "string" and test("^[1-9][0-9]*$")) and (.vg_free|type == "string" and test("^[0-9]+$"))))' "$vgs_json" >/dev/null; then rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; fi
    rootpxe_lvm_json_jq -r --arg uuid "$rootpxe_lvm_vg_uuid" '.report[0].vg[] | select(.vg_uuid == $uuid) | [.vg_name,.vg_uuid,.vg_extent_size,.vg_free] | @tsv' "$vgs_json" >"$vgs_rows" || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    while IFS=$'\t' read -r vg_name vg_uuid extent free; do
        vg_name=$(rootpxe_lvm_trim "$vg_name"); vg_uuid=$(rootpxe_lvm_trim "$vg_uuid"); extent=$(rootpxe_lvm_trim "$extent"); free=$(rootpxe_lvm_trim "$free")
        [[ $vg_uuid == "$rootpxe_lvm_vg_uuid" ]] || continue
        vg_count=$((vg_count + 1)); vg_row="$vg_name|$vg_uuid|$extent|$free"
    done <"$vgs_rows"
    [[ $vg_count -eq 1 ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    IFS='|' read -r vg_name vg_uuid rootpxe_lvm_vg_extent_bytes rootpxe_lvm_vg_free_bytes <<<"$vg_row"
    [[ $vg_name == "$rootpxe_lvm_vg_name" ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    [[ $rootpxe_lvm_vg_extent_bytes =~ ^[1-9][0-9]*$ && $rootpxe_lvm_vg_free_bytes =~ ^[0-9]+$ && $((rootpxe_lvm_pe_start_bytes)) -lt $((rootpxe_lvm_pv_bytes)) ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    local lv_name lv_uuid lv_path lv_size lv_attr segtype origin pool data metadata lv_identity
    if ! rootpxe_lvm_capture_report "$lvs_json" lvs --reportformat json --units b --nosuffix -o vg_name,vg_uuid,lv_name,lv_uuid,lv_path,lv_size,lv_attr,segtype,origin,pool_lv,data_lv,metadata_lv --select "vg_uuid=$rootpxe_lvm_vg_uuid" "$rootpxe_lvm_vg_name" || ! rootpxe_lvm_json_jq -e --arg name "$rootpxe_lvm_vg_name" --arg uuid "$rootpxe_lvm_vg_uuid" '(.report|type == "array" and length == 1 and ((.[0].lv? // [])|type == "array") and all((.[0].lv? // [])[]; (.vg_name == $name) and (.vg_uuid == $uuid) and (.lv_name|type == "string") and (.lv_uuid|type == "string") and (.lv_path|type == "string") and (.lv_size|type == "string" and test("^[1-9][0-9]*$")) and (.segtype|type == "string") and ((.origin == null or (.origin|type == "string")) and (.pool_lv == null or (.pool_lv|type == "string")) and (.data_lv == null or (.data_lv|type == "string")) and (.metadata_lv == null or (.metadata_lv|type == "string")))) )' "$lvs_json" >/dev/null; then rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; fi
    rootpxe_lvm_json_jq -r --arg name "$rootpxe_lvm_vg_name" --arg uuid "$rootpxe_lvm_vg_uuid" '.report[0].lv[] | select(.vg_name == $name and .vg_uuid == $uuid) | [.lv_name,.lv_uuid,.lv_path,.lv_size,.lv_attr,.segtype,(.origin // ""),(.pool_lv // ""),(.data_lv // ""),(.metadata_lv // "")] | @tsv' "$lvs_json" >"$lvs_rows" || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    while IFS=$'\t' read -r lv_name lv_uuid lv_path lv_size lv_attr segtype origin pool data metadata; do
        lv_name=$(rootpxe_lvm_trim "$lv_name"); lv_uuid=$(rootpxe_lvm_trim "$lv_uuid"); lv_path=$(rootpxe_lvm_trim "$lv_path"); lv_size=$(rootpxe_lvm_trim "$lv_size"); segtype=$(rootpxe_lvm_trim "$segtype"); origin=$(rootpxe_lvm_trim "$origin"); pool=$(rootpxe_lvm_trim "$pool"); data=$(rootpxe_lvm_trim "$data"); metadata=$(rootpxe_lvm_trim "$metadata")
        [[ -n $lv_name ]] || continue
        rootpxe_lvm_validate_mapper_name "$rootpxe_lvm_vg_name" "$lv_name" && rootpxe_lvm_safe_identifier "$lv_uuid" && [[ $lv_path == /dev/* && $lv_size =~ ^[1-9][0-9]*$ && $segtype == linear && -z $origin && -z $pool && -z $data && -z $metadata ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
        # Asking for segtype switches LVM reporting to segment rows.  A
        # multi-segment linear LV is still one LV, but every segment must
        # agree on its identity; do not silently collapse conflicting rows.
        lv_identity="$lv_name|$lv_path|$lv_size|$lv_attr|$origin|$pool|$data|$metadata"
        if [[ ${seen_lv_uuid[$lv_uuid]:-0} -eq 1 ]]; then
            [[ ${seen_lv_identity[$lv_uuid]:-} == "$lv_identity" ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
            continue
        fi
        [[ ${seen_lv_names[$lv_name]:-0} -eq 0 ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
        seen_lv_names[$lv_name]=1; seen_lv_uuid[$lv_uuid]=1; seen_lv_identity[$lv_uuid]="$lv_identity"
        printf '%s|%s|%s|%s\n' "$lv_name" "$lv_uuid" "$lv_path" "$lv_size" >>"$rootpxe_lvm_lv_facts_file"
    done <"$lvs_rows"
    [[ -s $rootpxe_lvm_lv_facts_file ]] || { rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"; rootpxe_lvm_reset_capture_facts; return 1; }
    rootpxe_lvm_remove_probe_files "$pvs_json" "$vgs_json" "$lvs_json" "$pvs_rows" "$vgs_rows" "$lvs_rows"
    rootpxe_lvm_active=yes
    export rootpxe_lvm_active rootpxe_lvm_facts_file rootpxe_lvm_lv_facts_file rootpxe_lvm_pv_path rootpxe_lvm_pv_number rootpxe_lvm_pv_uuid rootpxe_lvm_vg_name rootpxe_lvm_vg_uuid rootpxe_lvm_pv_bytes rootpxe_lvm_pe_start_bytes rootpxe_lvm_vg_extent_bytes rootpxe_lvm_vg_free_bytes
}
rootpxe_lvm_prepare_capture_lv_facts_single() {
    local facts="${rootpxe_lvm_lv_facts_file:-}" vg="${rootpxe_lvm_vg_name:-}" vg_uuid="${rootpxe_lvm_vg_uuid:-}"
    local stage states activated lvs_json prepare_rc=0
    [[ ${rootpxe_lvm_active:-no} == yes ]] || return 0
    [[ -r $facts && -n $vg && -n $vg_uuid ]] || return 1
    # Preflight supplies one immutable candidate per LV. Reject duplicate UUIDs
    # or paths before any activation so no incomplete plan can be published.
    awk -F'|' 'NF == 4 && $1 != "" && $2 != "" && $3 ~ /^\/dev\// && $4 ~ /^[1-9][0-9]*$/ && !seen_uuid[$2]++ && !seen_path[$3]++ { count++; next } { bad=1 } END { exit(count > 0 && !bad ? 0 : 1) }' "$facts" || return 1
    stage=$(mktemp "${facts}.prepared.XXXXXX") || return 1
    states=$(mktemp /tmp/rootpxe-lvm-lv-states.XXXXXX) || { rm -f -- "$stage"; return 1; }
    activated=$(mktemp /tmp/rootpxe-lvm-lv-activated.XXXXXX) || { rm -f -- "$stage" "$states"; return 1; }
    lvs_json=$(mktemp /tmp/rootpxe-lvm-lv-active.XXXXXX) || { rm -f -- "$stage" "$states" "$activated"; return 1; }
    chmod 600 "$stage" "$states" "$activated" "$lvs_json" || { rm -f -- "$stage" "$states" "$activated" "$lvs_json"; return 1; }
    (
        local name uuid path size extra query_uuid query_path active row_count source_count=0 state_count=0 fs cleanup_rc=0 lvs_output lvs_rc
        rootpxe_lvm_prepare_run() {
            local description="$1" output rc
            shift
            if output=$(rootpxe_lvm_native "$@" 2>&1); then
                return 0
            else
                rc=$?
            fi
            printf 'rootpxe LVM prepare: %s failed (rc=%s)' "$description" "$rc" >&2
            [[ -z $output ]] || printf ': %s' "$output" >&2
            printf '\n' >&2
            return "$rc"
        }
        rootpxe_lvm_prepare_cleanup() {
            local prepared_path rc=0
            while IFS= read -r prepared_path; do
                [[ -n $prepared_path ]] || continue
                rootpxe_lvm_prepare_run "lvchange -an $prepared_path" lvchange -an "$prepared_path" || rc=1
            done <"$activated"
            return "$rc"
        }
        rootpxe_lvm_prepare_signal() {
            rootpxe_lvm_prepare_cleanup || true
            rm -f -- "$stage" "$states" "$activated" "$lvs_json"
            trap - HUP INT TERM
            exit 1
        }
        trap rootpxe_lvm_prepare_signal HUP INT TERM
        if lvs_output=$(rootpxe_lvm_native lvs --reportformat json -o lv_uuid,lv_path,lv_active --select "vg_uuid=$vg_uuid" "$vg" 2>&1); then
            printf '%s\n' "$lvs_output" >"$lvs_json" || prepare_rc=1
        else
            lvs_rc=$?
            printf 'rootpxe LVM prepare: lvs query for VG %s failed (rc=%s): %s\n' "$vg" "$lvs_rc" "$lvs_output" >&2
            prepare_rc=1
        fi
        if [[ $prepare_rc -eq 0 ]] && ! rootpxe_lvm_json_jq -e --arg vg "$vg" '
          (.report|type == "array" and length == 1 and ((.[0].lv? // [])|type == "array") and
           # LVM 2.03 as built by Buildroot reports an inactive LV as "".
           # Keep accepting the documented spelling as well as that concrete,
           # unambiguous representation; any other state remains fail-closed.
           all((.[0].lv? // [])[]; (.lv_uuid|type == "string" and length > 0) and (.lv_path|type == "string" and startswith("/dev/")) and (.lv_active|IN("active","inactive",""))) and
           ([.[0].lv[].lv_uuid]|unique|length) == (.[0].lv|length) and
           ([.[0].lv[].lv_path]|unique|length) == (.[0].lv|length))
        ' "$lvs_json" >/dev/null; then
            prepare_rc=1
        elif ! rootpxe_lvm_json_jq -r '.report[0].lv[] | [.lv_uuid,.lv_path,.lv_active] | @tsv' "$lvs_json" >"$states"; then
            prepare_rc=1
        fi
        if [[ $prepare_rc -eq 0 ]]; then
            state_count=$(wc -l <"$states")
            [[ $state_count =~ ^[1-9][0-9]*$ ]] || prepare_rc=1
        fi
        while [[ $prepare_rc -eq 0 ]] && IFS='|' read -r name uuid path size extra; do
            [[ -n $name && -n $uuid && $path == /dev/* && $size =~ ^[1-9][0-9]*$ && -z $extra ]] || { prepare_rc=1; break; }
            source_count=$((source_count + 1))
            row_count=$(awk -F'\t' -v wanted="$uuid" '$1 == wanted { count++; row=$0 } END { if (count == 1) print row; else exit 1 }' "$states") || { prepare_rc=1; break; }
            IFS=$'\t' read -r query_uuid query_path active <<<"$row_count"
            [[ $query_uuid == "$uuid" && $query_path == "$path" ]] || { prepare_rc=1; break; }
            case $active in
                active) ;;
                inactive|'')
                    # Record cleanup intent before activation so a signal after
                    # a successful lvchange still restores the initial state.
                    printf '%s\n' "$path" >>"$activated" || { prepare_rc=1; break; }
                    rootpxe_lvm_prepare_run "lvchange -ay $path" lvchange -ay "$path" || { prepare_rc=1; break; }
                    ;;
                *) prepare_rc=1; break ;;
            esac
            fs=$(blkid -s TYPE -o value "$path" 2>/dev/null | tr -d '\r\n')
            case $fs in ext2|ext3|ext4|xfs|swap) ;; *) prepare_rc=1; break ;; esac
            printf '%s|%s|%s|%s|%s\n' "$name" "$uuid" "$path" "$size" "$fs" >>"$stage" || { prepare_rc=1; break; }
        done <"$facts"
        [[ $source_count -eq $state_count && $source_count -gt 0 ]] || prepare_rc=1
        rootpxe_lvm_prepare_cleanup || cleanup_rc=1
        if [[ $prepare_rc -ne 0 || $cleanup_rc -ne 0 ]]; then
            rm -f -- "$stage" "$states" "$activated" "$lvs_json"
            trap - HUP INT TERM
            exit 1
        fi
        mv "$stage" "$facts" || { rm -f -- "$stage" "$states" "$activated" "$lvs_json"; trap - HUP INT TERM; exit 1; }
        rm -f -- "$states" "$activated" "$lvs_json"
        trap - HUP INT TERM
        exit 0
    )
    prepare_rc=$?
    [[ $prepare_rc -eq 0 ]] || return 1
    return 0
}

rootpxe_xfs_capture_preflight() {
    local device="$1" mount_point="" primary_error="" repair_output repair_rc
    rootpxe_xfs_capture_error=""
    [[ -n $device ]] || { rootpxe_xfs_capture_error=invalid_device; return 1; }
    findmnt -rn -S "$device" >/dev/null 2>&1
    case $? in
        0) rootpxe_xfs_capture_error=source_mounted; return 1 ;;
        1) ;;
        *) rootpxe_xfs_capture_error=mount_state_check_failed; return 1 ;;
    esac
    mount_point=$(mktemp -d /tmp/rootpxe-xfs-capture.XXXXXX) || { rootpxe_xfs_capture_error=temp_mountpoint_failed; return 1; }
    [[ ${rootpxe_capture_direct:-no} != yes ]] || rootpxe_capture_xfs_mountpoint=$mount_point
    if ! mount -t xfs -o rw,nouuid "$device" "$mount_point"; then
        primary_error=log_replay_mount_failed
    elif ! umount "$mount_point"; then
        primary_error=log_replay_unmount_failed
        if umount "$mount_point" >/dev/null 2>&1; then unset rootpxe_capture_xfs_mountpoint; fi
    else
        unset rootpxe_capture_xfs_mountpoint
        repair_output=$(xfs_repair -n "$device" 2>&1)
        repair_rc=$?
        if [[ $repair_rc -ne 0 ]]; then
            [[ -z $repair_output ]] || printf '%s\n' "$repair_output" >&2
            primary_error=post_replay_check_failed
        fi
    fi
    if [[ -n $mount_point ]] && ! rmdir "$mount_point" >/dev/null 2>&1 && [[ -z $primary_error ]]; then
        primary_error=temp_cleanup_failed
    fi
    [[ -d $mount_point ]] || unset rootpxe_capture_xfs_mountpoint
    [[ -z $primary_error ]] || { rootpxe_xfs_capture_error=$primary_error; return 1; }
}

# An XFS image captured by an older PXEOS environment can retain an
# un-replayed journal. xfs_repair -n rejects it by design, so replay only the
# exact diagnostic observed in production; every other failure stays closed.
rootpxe_xfs_restore_postcheck() {
    local device="$1" mount_point="" primary_error="" repair_output initial_repair_output="" repair_rc mount_state
    rootpxe_xfs_restore_error=""
    [[ -n $device ]] || { rootpxe_xfs_restore_error=invalid_device; return 1; }
    repair_output=$(xfs_repair -n "$device" 2>&1)
    repair_rc=$?
    [[ $repair_rc -eq 0 ]] && return 0
    [[ $repair_output == *'valuable metadata changes in a log'* ]] || {
        [[ -z $repair_output ]] || printf '%s\n' "$repair_output" >&2
        rootpxe_xfs_restore_error=post_restore_inconsistent
        return 1
    }
    initial_repair_output=$repair_output
    findmnt -rn -S "$device" >/dev/null 2>&1
    mount_state=$?
    case $mount_state in
        0) rootpxe_xfs_restore_error=device_mounted; return 1 ;;
        1) ;;
        *) rootpxe_xfs_restore_error=mount_state_query_failed; return 1 ;;
    esac
    mount_point=$(mktemp -d /tmp/rootpxe-xfs-restore.XXXXXX) || {
        rootpxe_xfs_restore_error=temp_create_failed
        return 1
    }
    if ! mount -t xfs -o rw,nouuid "$device" "$mount_point"; then
        primary_error=dirty_log_replay_mount_failed
    elif ! umount "$mount_point"; then
        primary_error=dirty_log_replay_unmount_failed
        umount "$mount_point" >/dev/null 2>&1 || true
    else
        repair_output=$(xfs_repair -n "$device" 2>&1)
        repair_rc=$?
        [[ $repair_rc -eq 0 ]] || primary_error=post_replay_check_failed
    fi
    if [[ -n $mount_point ]] && ! rmdir "$mount_point" >/dev/null 2>&1 && [[ -z $primary_error ]]; then
        primary_error=temp_cleanup_failed
    fi
    [[ -z $primary_error ]] || {
        [[ -z $initial_repair_output ]] || printf '%s\n' "$initial_repair_output" >&2
        [[ $repair_output == "$initial_repair_output" || -z $repair_output ]] || printf '%s\n' "$repair_output" >&2
        rootpxe_xfs_restore_error=$primary_error
        return 1
    }
}

# Activate one captured VG without leaking vgchange/udev diagnostics on the
# success path.  Failed activation remains visible through the wrapped console
# formatter, is deactivated defensively, and preserves the original status.
rootpxe_activate_lvm_vg() {
    local vg_uuid="$1" vg_name="$2" rc=0
    rootpxe_run_logged_mutation vgchange "$vg_name" vgchange -ay --select "vg_uuid=$vg_uuid" "$vg_name" || rc=$?
    if [[ $rc -ne 0 ]]; then
        rootpxe_task_console_failure ERROR "Volume group activation failed: $vg_name (exit $rc)." 'CODE=LVM_VG_ACTIVATION_FAILED'
        rootpxe_run_logged_mutation vgchange "$vg_name" vgchange -an --select "vg_uuid=$vg_uuid" "$vg_name" || true
        return "$rc"
    fi
    return 0
}

rootpxe_capture_lvm_volumes_single() {
    local image_path="$1" fragment_path="${rootpxe_lvm_capture_fragment_path:-}" pv_artifact vg_artifact lv_name lv_uuid lv_path lv_size fs swap_uuid artifact fifo=/tmp/pigz1 producer writer progress_decoder min_bytes pv_min_bytes stage vg_active=no vg_cleanup_attempted=no rootpxe_lvm_capture_status_file rootpxe_lvm_capture_status_rc lvm_schema_stderr lvm_schema_rc vgchange_rc=0
    rootpxe_lvm_capture_error_code=LVM_CAPTURE_FAILED
    rootpxe_lvm_capture_error_reason=unknown
    [[ ${rootpxe_lvm_active:-no} == yes && ${rootpxe_lvm_captured:-no} != yes ]] || return 0
    rootpxe_lvm_is_pv_partition "$rootpxe_lvm_pv_path" || return 1
    if ! rootpxe_lvm_capture_lv_facts_prepared "${rootpxe_lvm_lv_facts_file:-/dev/null}"; then
        rootpxe_lvm_prepare_capture_lv_facts_single || return 1
    fi
    rootpxe_lvm_validate_capture_artifact_names "$rootpxe_lvm_lv_facts_file" "$rootpxe_lvm_pv_number" || return 1
    rootpxe_partition_progress_item "d1:p${rootpxe_lvm_pv_number}" preparing - "准备抓取 LVM 物理卷"
    rootpxe_lvm_capture_status_file=$(mktemp /tmp/rootpxe-lvm-capture-status.XXXXXX) || return 1
    stage=$(mktemp -d "$image_path/.rootpxe-lvm.XXXXXX") || { rm -f -- "$rootpxe_lvm_capture_status_file"; return 1; }
    (
    rootpxe_capture_lvm_cleanup_vg() {
        [[ $vg_active == yes && $vg_cleanup_attempted == no ]] || return 0
        vg_cleanup_attempted=yes
        if rootpxe_lvm_native vgchange -an --select "vg_uuid=$rootpxe_lvm_vg_uuid" "$rootpxe_lvm_vg_name" >/dev/null 2>&1; then
            vg_active=no
            return 0
        fi
        printf 'PXEOS_STAGE=lvm_capture CODE=LVM_CAPTURE_CLEANUP_FAILED REASON=vg_deactivation_failed\n' >&2
        return 1
    }
    rootpxe_capture_lvm_cleanup_exit() {
        local primary_rc=$? xfs_still_mounted=no
        trap - EXIT HUP INT TERM
        rm -f -- "$fifo" || true
        if [[ -n ${rootpxe_capture_xfs_mountpoint:-} ]]; then
            if mountpoint -q "$rootpxe_capture_xfs_mountpoint" 2>/dev/null; then
                if umount "$rootpxe_capture_xfs_mountpoint" >/dev/null 2>&1; then
                    rmdir "$rootpxe_capture_xfs_mountpoint" >/dev/null 2>&1 || true
                    unset rootpxe_capture_xfs_mountpoint
                else
                    xfs_still_mounted=yes
                    printf '%s|%s|%s\n' XFS_CAPTURE_PREFLIGHT_FAILED xfs_unmount_failed "$rootpxe_capture_xfs_mountpoint" >"$rootpxe_lvm_capture_status_file"
                    [[ $primary_rc -ne 0 ]] || primary_rc=1
                fi
            else
                rmdir "$rootpxe_capture_xfs_mountpoint" >/dev/null 2>&1 || true
                unset rootpxe_capture_xfs_mountpoint
            fi
        fi
        if [[ $xfs_still_mounted == no ]]; then
            if ! rootpxe_capture_lvm_cleanup_vg && [[ $primary_rc -eq 0 ]]; then
                printf '%s|%s\n' LVM_CAPTURE_CLEANUP_FAILED vg_deactivation_failed >"$rootpxe_lvm_capture_status_file"
                primary_rc=1
            fi
        fi
        rm -rf -- "$stage" || true
        exit "$primary_rc"
    }
    trap rootpxe_capture_lvm_cleanup_exit EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    trap 'exit 129' HUP
    pv_artifact="d1p${rootpxe_lvm_pv_number}.lvm.pv.meta"; vg_artifact="d1p${rootpxe_lvm_pv_number}.lvm.vg.cfg"
    rootpxe_safe_relative_path "$pv_artifact" >/dev/null && rootpxe_safe_relative_path "$vg_artifact" >/dev/null || return 1
    if rootpxe_activate_lvm_vg "$rootpxe_lvm_vg_uuid" "$rootpxe_lvm_vg_name"; then
        :
    else
        vgchange_rc=$?
        return "$vgchange_rc"
    fi
    vg_active=yes
    rootpxe_partition_progress_item "d1:p${rootpxe_lvm_pv_number}" running - "正在抓取 LVM 逻辑卷"
    if declare -F rootpxe_display_metadata_collect_lvm >/dev/null 2>&1; then
        if rootpxe_display_metadata_collect_lvm; then
            :
        else
            display_lvm_status=$?
            if [[ $display_lvm_status -eq 2 ]]; then
                printf '%s|%s\n' DISPLAY_METADATA_CLEANUP_FAILED read_only_probe_cleanup_failed >"$rootpxe_lvm_capture_status_file"
                return 1
            fi
            rootpxe_console_message WARN 'LVM capture display metadata was unavailable; continuing without optional source mappings.'
        fi
    fi
    LC_ALL=C rootpxe_lvm_native pvdisplay -m --units b "$rootpxe_lvm_pv_path" >"$stage/$pv_artifact" 2>/dev/null || return 1
    rootpxe_lvm_native vgcfgbackup -f "$stage/$vg_artifact" "$rootpxe_lvm_vg_name" >/dev/null 2>&1 || return 1
    : >"$stage/d1.lvm.capture.tsv" || return 1
    while IFS='|' read -r lv_name lv_uuid lv_path lv_size fs extra; do
        artifact=""; swap_uuid=""
        [[ -n $lv_name && -n $lv_uuid && $lv_path == /dev/* && $lv_size =~ ^[1-9][0-9]*$ && -z $extra ]] || return 1
        case $fs in ext2|ext3|ext4|xfs|swap) ;; *) return 1;; esac
        if [[ $fs == swap ]]; then
            swap_uuid=$(blkid -s UUID -o value "$lv_path" 2>/dev/null | tr -d '\r\n')
            [[ -n $swap_uuid ]] || return 1
        fi
        # n images preserve the source layout while capturing.  The original
        # logical-volume size is therefore also its minimum deployment size.
        min_bytes="$lv_size"; producer=0; writer=0
        if [[ $fs != swap ]]; then
            artifact="d1p${rootpxe_lvm_pv_number}.lvm.lv.${lv_name}.img"; rootpxe_safe_relative_path "$artifact" >/dev/null || return 1
            if [[ $fs == xfs ]] && ! rootpxe_xfs_capture_preflight "$lv_path"; then
                printf '%s|%s\n' XFS_CAPTURE_PREFLIGHT_FAILED "lv_${lv_name}_${rootpxe_xfs_capture_error:-unknown}" >"$rootpxe_lvm_capture_status_file"
                return 1
            fi
            rm -f "$fifo" || return 1
            if ! rootpxe_partclone_progress_prepare; then
                rm -f "$fifo"
                return 1
            fi
            if ! uploadFormat "$fifo" "$stage/$artifact"; then
                rootpxe_partclone_progress_abort || true
                rm -f "$fifo"
                return 1
            fi
            rootpxe_partition_progress_item "d1:p${rootpxe_lvm_pv_number}:lv:${lv_uuid}" running 0 "开始复制逻辑卷"
            rootpxe_partition_progress_current_item "d1:p${rootpxe_lvm_pv_number}:lv:${lv_uuid}"
            rootpxe_partclone_progress_start_collector
            if [[ $fs == xfs ]]; then
                if declare -F rootpxe_capture_run_producer >/dev/null 2>&1; then
                    LC_ALL=C TERM="$rootpxe_partclone_progress_term" rootpxe_capture_run_producer partclone.xfs "${rootpxe_partclone_progress_args[@]}" -cs "$lv_path" -O "$fifo" -f 1 -a0 2>"$rootpxe_partclone_progress_stderr_target"
                else
                    LC_ALL=C TERM="$rootpxe_partclone_progress_term" partclone.xfs "${rootpxe_partclone_progress_args[@]}" -cs "$lv_path" -O "$fifo" -f 1 -a0 2>"$rootpxe_partclone_progress_stderr_target"
                fi
            else
                if declare -F rootpxe_capture_run_producer >/dev/null 2>&1; then
                    LC_ALL=C TERM="$rootpxe_partclone_progress_term" rootpxe_capture_run_producer partclone.extfs "${rootpxe_partclone_progress_args[@]}" -cs "$lv_path" -O "$fifo" -f 1 -a0 2>"$rootpxe_partclone_progress_stderr_target"
                else
                    LC_ALL=C TERM="$rootpxe_partclone_progress_term" partclone.extfs "${rootpxe_partclone_progress_args[@]}" -cs "$lv_path" -O "$fifo" -f 1 -a0 2>"$rootpxe_partclone_progress_stderr_target"
                fi
            fi
            producer=$?; rootpxe_partclone_progress_wait; progress_decoder=$?; rootpxe_wait_for_writer "$rootpxe_last_writer_pid"; writer=$?
            [[ $producer -eq 0 ]] || { printf '%s|%s\n' LVM_LV_PARTCLONE_FAILED "lv_${lv_name}_${fs}" >"$rootpxe_lvm_capture_status_file"; rm -f "$fifo"; return 1; }
            [[ $progress_decoder -eq 0 ]] || { printf '%s|%s\n' LVM_LV_PARTCLONE_FAILED "lv_${lv_name}_${fs}_progress" >"$rootpxe_lvm_capture_status_file"; rm -f "$fifo"; return 1; }
            [[ $writer -eq 0 ]] || { printf '%s|%s\n' LVM_LV_WRITER_FAILED "lv_${lv_name}_${fs}" >"$rootpxe_lvm_capture_status_file"; rm -f "$fifo"; return 1; }
            mv "$stage/$artifact.000" "$stage/$artifact" >/dev/null 2>&1 || return 1
            rootpxe_partition_progress_item "d1:p${rootpxe_lvm_pv_number}:lv:${lv_uuid}" completed 100 "逻辑卷抓取完成"
            rootpxe_partition_progress_clear_current_item
        elif [[ $fs == swap ]]; then
            rootpxe_partition_progress_item "d1:p${rootpxe_lvm_pv_number}:lv:${lv_uuid}" completed - "交换逻辑卷元数据已保存"
        fi
        printf '%s|%s|%s|%s|%s|%s|%s\n' "$lv_name" "$lv_uuid" "$lv_size" "$min_bytes" "$fs" "$artifact" "$swap_uuid" >>"$stage/d1.lvm.capture.tsv" || return 1
    done <"$rootpxe_lvm_lv_facts_file"
    pv_min_bytes="$rootpxe_lvm_pv_bytes"
    lvm_schema_stderr="$stage/d1.lvm.schema.stderr"
    jq -n --arg pv_uuid "$rootpxe_lvm_pv_uuid" --arg vg_uuid "$rootpxe_lvm_vg_uuid" --arg vg_name "$rootpxe_lvm_vg_name" --arg pv_artifact "$pv_artifact" --arg vg_artifact "$vg_artifact" --argjson part "$rootpxe_lvm_pv_number" --argjson pv_bytes "$rootpxe_lvm_pv_bytes" --argjson pv_min "$pv_min_bytes" --argjson pe_start "$rootpxe_lvm_pe_start_bytes" --argjson extent "$rootpxe_lvm_vg_extent_bytes" --argjson free "$rootpxe_lvm_vg_free_bytes" --rawfile lvs "$stage/d1.lvm.capture.tsv" '
      {version:1,captureMode:"per_lv",resizePolicy:"grow_only",pvs:[{partitionNumber:$part,uuid:$pv_uuid,vgUuid:$vg_uuid,originalBytes:$pv_bytes,minBytes:$pv_min,peStartBytes:$pe_start,artifact:$pv_artifact,vgConfigArtifact:$vg_artifact}],vgs:[{name:$vg_name,uuid:$vg_uuid,extentBytes:$extent,pvPartitionNumbers:[$part],originalFreeBytes:$free,lvs:($lvs|split("\n")|map(select(length>0)|split("|")|. as $row|{name:$row[0],uuid:$row[1],layout:"linear",originalBytes:($row[2]|tonumber),minBytes:($row[3]|tonumber),fs:$row[4],role:(if $row[4]=="swap" then "swap" else "data" end),resizable:(["ext2","ext3","ext4","xfs"]|index($row[4]) != null),artifact:$row[5],swapUuid:(if $row[4]=="swap" then $row[6] else "" end)}))}]} ' >"$stage/d1.lvm.schema.json" 2>"$lvm_schema_stderr"
    lvm_schema_rc=$?
    if [[ $lvm_schema_rc -ne 0 ]]; then
        cat "$lvm_schema_stderr" >&2
        printf '%s|%s\n' LVM_SCHEMA_GENERATION_FAILED "jq_rc_${lvm_schema_rc}" >"$rootpxe_lvm_capture_status_file"
        return 1
    fi
    jq -e '.version == 1 and .captureMode == "per_lv" and .resizePolicy == "grow_only" and (.pvs|length) == 1 and (.vgs|length) == 1' "$stage/d1.lvm.schema.json" >/dev/null || return 1
    rm -f -- "$stage/d1.lvm.capture.tsv" || return 1
    [[ ( -n $fragment_path || ! -e "$image_path/d1.lvm.schema.json" ) && ! -e "$image_path/$pv_artifact" && ! -e "$image_path/$vg_artifact" && ! -e "$image_path/d1p${rootpxe_lvm_pv_number}.img" && ! -e "$image_path/d1p${rootpxe_lvm_pv_number}.img.000" ]] || return 1
    while IFS='|' read -r lv_name lv_uuid lv_path lv_size fs extra; do
        [[ -z ${extra:-} ]] || return 1
        [[ $fs == swap ]] && continue
        artifact="d1p${rootpxe_lvm_pv_number}.lvm.lv.${lv_name}.img"
        mv "$stage/$artifact" "$image_path/$artifact" || return 1
    done <"$rootpxe_lvm_lv_facts_file"
    mv "$stage/$pv_artifact" "$image_path/$pv_artifact" || return 1
    mv "$stage/$vg_artifact" "$image_path/$vg_artifact" || return 1
    # 成功停用自有 VG 后才能发布完成标记；EXIT 只为前序失败兜底清理。
    if ! rootpxe_capture_lvm_cleanup_vg; then
        printf '%s|%s\n' LVM_CAPTURE_CLEANUP_FAILED vg_deactivation_failed >"$rootpxe_lvm_capture_status_file"
        return 1
    fi
    # A dispatcher receives a private per-group fragment.  Only it can merge
    # all fragments and publish the image-level commit marker.
    if [[ -n $fragment_path ]]; then
        [[ ! -e $fragment_path ]] && mv "$stage/d1.lvm.schema.json" "$fragment_path" || return 1
    else
        mv "$stage/d1.lvm.schema.json" "$image_path/d1.lvm.schema.json" || return 1
    fi
    )
    rootpxe_lvm_capture_status_rc=$?
    if [[ $rootpxe_lvm_capture_status_rc -ne 0 && -r $rootpxe_lvm_capture_status_file ]]; then
        local leaked_xfs_mount=''
        IFS='|' read -r rootpxe_lvm_capture_error_code rootpxe_lvm_capture_error_reason leaked_xfs_mount <"$rootpxe_lvm_capture_status_file" || true
        [[ -z $leaked_xfs_mount ]] || rootpxe_capture_xfs_mountpoint="$leaked_xfs_mount"
    fi
    rm -f -- "$rootpxe_lvm_capture_status_file"
    if [[ $rootpxe_lvm_capture_status_rc -ne 0 ]]; then
        rootpxe_partition_progress_item "d1:p${rootpxe_lvm_pv_number}" failed - "LVM 逻辑卷抓取失败"
        return 1
    fi
    rootpxe_lvm_captured=yes
    export rootpxe_lvm_captured
    rootpxe_partition_progress_item "d1:p${rootpxe_lvm_pv_number}" completed - "LVM 物理卷及逻辑卷抓取完成"
}

# Multi-PV capture remains intentionally bounded: every selected PV is paired
# with exactly one VG by the existing single-group verifier.  This manifest is
# internal-only; the public schema continues to use its established pvs/vgs
# arrays.  The manifest is frozen before any capture writer is started.
rootpxe_lvm_capture_group_load() {
    local line="$1" extra
    IFS='|' read -r rootpxe_lvm_pv_number rootpxe_lvm_pv_path rootpxe_lvm_pv_uuid rootpxe_lvm_vg_name rootpxe_lvm_vg_uuid rootpxe_lvm_pv_bytes rootpxe_lvm_pe_start_bytes rootpxe_lvm_vg_extent_bytes rootpxe_lvm_vg_free_bytes rootpxe_lvm_facts_file rootpxe_lvm_lv_facts_file extra <<<"$line"
    [[ -z $extra && $rootpxe_lvm_pv_number =~ ^[1-9][0-9]*$ && $rootpxe_lvm_pv_path == /dev/* && $rootpxe_lvm_pv_bytes =~ ^[1-9][0-9]*$ && $rootpxe_lvm_pe_start_bytes =~ ^[0-9]+$ && $rootpxe_lvm_vg_extent_bytes =~ ^[1-9][0-9]*$ && $rootpxe_lvm_vg_free_bytes =~ ^[0-9]+$ && -r $rootpxe_lvm_facts_file && -r $rootpxe_lvm_lv_facts_file ]] || return 1
    rootpxe_lvm_safe_identifier "$rootpxe_lvm_pv_uuid" && rootpxe_lvm_safe_identifier "$rootpxe_lvm_vg_uuid" && rootpxe_lvm_validate_vg_name "$rootpxe_lvm_vg_name" || return 1
    # Captured is a dispatcher-wide completion flag.  Never carry it into the
    # next internal single-group executor or that executor would silently
    # skip its fragment and leave an incomplete schema.
    unset rootpxe_lvm_captured
    rootpxe_lvm_active=yes
    export rootpxe_lvm_active rootpxe_lvm_facts_file rootpxe_lvm_lv_facts_file rootpxe_lvm_pv_path rootpxe_lvm_pv_number rootpxe_lvm_pv_uuid rootpxe_lvm_vg_name rootpxe_lvm_vg_uuid rootpxe_lvm_pv_bytes rootpxe_lvm_pe_start_bytes rootpxe_lvm_vg_extent_bytes rootpxe_lvm_vg_free_bytes
}

rootpxe_lvm_capture_preflight() {
    local disk="$1" image_path="$2" scan rows candidate member member_type target_part group_pv pv_copy lv_copy number lv_name lv_uuid lv_path lv_size
    local -A seen_pv=() seen_pv_uuid=() seen_vg_uuid=() seen_vg_name=() seen_lv_uuid=() target_lvm_parts=() scanned_lvm_parts=()
    # A new public capture transaction supersedes any fully captured manifest.
    # Internal per-group preflight uses the _single helper and never reaches
    # this boundary, so its frozen facts remain available to later partitions.
    rootpxe_lvm_cleanup_capture_groups
    rootpxe_lvm_reset_capture_facts
    command -v pvs >/dev/null 2>&1 || return 1
    getPartitions "$disk"
    [[ -n ${parts:-} ]] || return 1
    # Preserve the original disk-wide topology gate even when there are no
    # LVM PV rows.  Otherwise a LUKS/mdraid member could be misclassified as
    # an ordinary no-LVM capture by the multi-group wrapper.
    for member in $parts; do
        member_type=$(blkid -s TYPE -o value "$member" 2>/dev/null | tr -d '\r\n')
        case $member_type in
            crypto_LUKS|linux_raid_member) return 1 ;;
            LVM2_member) target_lvm_parts[$member]=1 ;;
        esac
    done
    scan=$(mktemp /tmp/rootpxe-lvm-groups-scan.XXXXXX) || return 1
    rows=$(mktemp /tmp/rootpxe-lvm-groups-rows.XXXXXX) || { rm -f -- "$scan"; return 1; }
    chmod 600 "$scan" "$rows" || { rm -f -- "$scan" "$rows"; return 1; }
    if ! rootpxe_lvm_capture_report "$scan" pvs --reportformat json --units b --nosuffix -o pv_name || ! rootpxe_lvm_json_jq -e '(.report|type=="array" and length==1 and ((.[0].pv? // [])|type=="array") and all((.[0].pv? // [])[]; (.pv_name|type=="string")))' "$scan" >/dev/null || ! rootpxe_lvm_json_jq -r '.report[0].pv[]|.pv_name' "$scan" >"$rows"; then
        rm -f -- "$scan" "$rows"; return 1
    fi
    rootpxe_lvm_groups_dir=$(mktemp -d /tmp/rootpxe-lvm-groups.XXXXXX) || { rm -f -- "$scan" "$rows"; return 1; }
    chmod 700 "$rootpxe_lvm_groups_dir" || { rm -f -- "$scan" "$rows"; return 1; }
    rootpxe_lvm_groups_file="$rootpxe_lvm_groups_dir/groups"
    : >"$rootpxe_lvm_groups_file" || { rm -f -- "$scan" "$rows"; return 1; }
    chmod 600 "$rootpxe_lvm_groups_file" || { rm -f -- "$scan" "$rows"; return 1; }
    rootpxe_lvm_group_dispatch=yes
    while IFS= read -r candidate; do
        candidate=$(rootpxe_lvm_trim "$candidate")
        [[ -n $candidate && ${target_lvm_parts[$candidate]:-0} -eq 1 ]] && scanned_lvm_parts[$candidate]=1
        member=no; for target_part in $parts; do [[ $target_part == "$candidate" ]] && { member=yes; break; }; done
        [[ -n $candidate && $member == yes ]] || continue
        group_pv="$candidate"; rootpxe_lvm_group_pv_path="$group_pv"; export rootpxe_lvm_group_pv_path
        rootpxe_lvm_capture_preflight_single "$disk" "$image_path" || { rm -f -- "$scan" "$rows"; rootpxe_lvm_cleanup_capture_groups; return 1; }
        [[ ${rootpxe_lvm_active:-no} == yes ]] || { rm -f -- "$scan" "$rows"; rootpxe_lvm_cleanup_capture_groups; return 1; }
        number="$rootpxe_lvm_pv_number"
        [[ ${seen_pv[$number]:-0} -eq 0 && ${seen_pv_uuid[$rootpxe_lvm_pv_uuid]:-0} -eq 0 && ${seen_vg_uuid[$rootpxe_lvm_vg_uuid]:-0} -eq 0 && ${seen_vg_name[$rootpxe_lvm_vg_name]:-0} -eq 0 ]] || { rm -f -- "$scan" "$rows"; rootpxe_lvm_cleanup_capture_groups; return 1; }
        seen_pv[$number]=1; seen_pv_uuid[$rootpxe_lvm_pv_uuid]=1; seen_vg_uuid[$rootpxe_lvm_vg_uuid]=1; seen_vg_name[$rootpxe_lvm_vg_name]=1
        pv_copy="$rootpxe_lvm_groups_dir/p${number}.pv"; lv_copy="$rootpxe_lvm_groups_dir/p${number}.lv"
        cp -- "$rootpxe_lvm_facts_file" "$pv_copy" && cp -- "$rootpxe_lvm_lv_facts_file" "$lv_copy" || { rm -f -- "$scan" "$rows"; rootpxe_lvm_cleanup_capture_groups; return 1; }
        while IFS='|' read -r lv_name lv_uuid lv_path lv_size; do
            [[ -n $lv_name && -n $lv_uuid && -n $lv_path && $lv_size =~ ^[1-9][0-9]*$ && ${seen_lv_uuid[$lv_uuid]:-0} -eq 0 ]] || { rm -f -- "$scan" "$rows"; rootpxe_lvm_cleanup_capture_groups; return 1; }
            seen_lv_uuid[$lv_uuid]=1
        done <"$lv_copy"
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$number" "$rootpxe_lvm_pv_path" "$rootpxe_lvm_pv_uuid" "$rootpxe_lvm_vg_name" "$rootpxe_lvm_vg_uuid" "$rootpxe_lvm_pv_bytes" "$rootpxe_lvm_pe_start_bytes" "$rootpxe_lvm_vg_extent_bytes" "$rootpxe_lvm_vg_free_bytes" "$pv_copy" "$lv_copy" >>"$rootpxe_lvm_groups_file" || { rm -f -- "$scan" "$rows"; rootpxe_lvm_cleanup_capture_groups; return 1; }
    done <"$rows"
    unset rootpxe_lvm_group_pv_path
    rm -f -- "$scan" "$rows"
    for target_part in "${!target_lvm_parts[@]}"; do
        [[ ${scanned_lvm_parts[$target_part]:-0} -eq 1 ]] || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    done
    rootpxe_lvm_group_count=$(wc -l <"$rootpxe_lvm_groups_file")
    if [[ $rootpxe_lvm_group_count == 0 ]]; then rootpxe_lvm_cleanup_capture_groups; rootpxe_lvm_active=no; export rootpxe_lvm_active; return 0; fi
    [[ $rootpxe_lvm_group_count =~ ^[1-9][0-9]*$ ]] || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    rootpxe_lvm_capture_group_load "$(head -n 1 "$rootpxe_lvm_groups_file")" || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    export rootpxe_lvm_group_dispatch rootpxe_lvm_groups_dir rootpxe_lvm_groups_file rootpxe_lvm_group_count
}

rootpxe_lvm_prepare_capture_lv_facts() {
    local line
    [[ ${rootpxe_lvm_group_dispatch:-no} == yes ]] || { rootpxe_lvm_prepare_capture_lv_facts_single; return; }
    [[ -r ${rootpxe_lvm_groups_file:-} ]] || return 1
    while IFS= read -r line; do
        rootpxe_lvm_capture_group_load "$line" || return 1
        rootpxe_lvm_capture_lv_facts_prepared "$rootpxe_lvm_lv_facts_file" || rootpxe_lvm_prepare_capture_lv_facts_single || return 1
        # group_load points the single executor at the manifest's own LV
        # facts file, so its atomic rewrite already updates the frozen entry.
    done <"$rootpxe_lvm_groups_file"
}

rootpxe_capture_lvm_volumes() {
    local image_path="$1" line fragment combined capture_stage artifact artifacts_file
    local -a fragments=()
    [[ ${rootpxe_lvm_group_dispatch:-no} == yes ]] || { rootpxe_capture_lvm_volumes_single "$image_path"; return; }
    if [[ ${rootpxe_lvm_captured:-no} == yes && -e "$image_path/d1.lvm.schema.json" ]]; then return 0; fi
    [[ -r ${rootpxe_lvm_groups_file:-} && ${rootpxe_lvm_group_count:-0} =~ ^[1-9][0-9]*$ && ! -e "$image_path/d1.lvm.schema.json" ]] || return 1
    # Freeze prepared facts and reject payload-name case collisions across
    # every group before creating any image staging directory or writer.
    rootpxe_lvm_prepare_capture_lv_facts || return 1
    while IFS= read -r line; do
        rootpxe_lvm_capture_group_load "$line" || return 1
        rootpxe_lvm_validate_capture_artifact_names "$rootpxe_lvm_lv_facts_file" "$rootpxe_lvm_pv_number" || return 1
    done <"$rootpxe_lvm_groups_file"
    rootpxe_lvm_capture_stage_parent="$image_path"
    capture_stage=$(mktemp -d "$image_path/.rootpxe-lvm-groups.XXXXXX") || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    rootpxe_lvm_capture_stage="$capture_stage"
    chmod 700 "$capture_stage" || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    while IFS= read -r line; do
        rootpxe_lvm_capture_group_load "$line" || { rootpxe_lvm_cleanup_capture_groups; return 1; }
        fragment="$rootpxe_lvm_groups_dir/p${rootpxe_lvm_pv_number}.schema.json"
        rootpxe_lvm_capture_fragment_path="$fragment"; export rootpxe_lvm_capture_fragment_path
        # A group never publishes into the image directory directly.  All
        # sidecars and payloads remain in this root-owned staging directory
        # until every group has completed and the combined manifest validates.
        rootpxe_capture_lvm_volumes_single "$capture_stage" || { rootpxe_lvm_cleanup_capture_groups; return 1; }
        [[ -r $fragment ]] || { rootpxe_lvm_cleanup_capture_groups; return 1; }
        fragments+=("$fragment")
    done <"$rootpxe_lvm_groups_file"
    unset rootpxe_lvm_capture_fragment_path
    # Keep the commit marker on the image backend with the staged payloads so
    # the final rename cannot degrade into a cross-filesystem copy.
    combined="$capture_stage/combined.schema.json"
    rootpxe_lvm_json_jq -s 'reduce .[] as $group ({version:1,captureMode:"per_lv",resizePolicy:"grow_only",pvs:[],vgs:[]}; .pvs += $group.pvs | .vgs += $group.vgs)' "${fragments[@]}" >"$combined" || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    rootpxe_lvm_json_jq -e --argjson count "$rootpxe_lvm_group_count" '
      .version==1 and .captureMode=="per_lv" and .resizePolicy=="grow_only" and
      (.pvs|length)==$count and (.vgs|length)==$count and
      ([.pvs[].partitionNumber]|unique|length)==$count and ([.pvs[].uuid]|unique|length)==$count and
      ([.vgs[].uuid]|unique|length)==$count and ([.vgs[].name]|unique|length)==$count and
      ([.vgs[]|.lvs[]|.uuid]|unique|length)==([.vgs[]|.lvs[]]|length) and
      ([.pvs[] | (.artifact,.vgConfigArtifact)] + [.vgs[]|.lvs[]|select(.artifact != "")|.artifact] | map(ascii_downcase) | unique | length) == ([.pvs[] | (.artifact,.vgConfigArtifact)] + [.vgs[]|.lvs[]|select(.artifact != "")|.artifact] | length) and
      (. as $schema | all($schema.pvs[]; . as $pv | ([$schema.vgs[]|select(.uuid == $pv.vgUuid and .pvPartitionNumbers == [$pv.partitionNumber])]|length)==1))
    ' "$combined" >/dev/null || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    artifacts_file="$rootpxe_lvm_groups_dir/artifacts"
    rootpxe_lvm_json_jq -r '[.pvs[] | (.artifact,.vgConfigArtifact)] + [.vgs[]|.lvs[]|select(.artifact != "")|.artifact] | .[]' "$combined" >"$artifacts_file" || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    while IFS= read -r artifact; do
        artifact=$(rootpxe_lvm_trim "$artifact")
        rootpxe_lvm_storage_filename "$artifact" && rootpxe_safe_relative_path "$artifact" >/dev/null && [[ -r "$capture_stage/$artifact" && ! -e "$image_path/$artifact" ]] || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    done <"$artifacts_file"
    while IFS= read -r artifact; do
        artifact=$(rootpxe_lvm_trim "$artifact")
        mv "$capture_stage/$artifact" "$image_path/$artifact" || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    done <"$artifacts_file"
    mv "$combined" "$image_path/d1.lvm.schema.json" || { rootpxe_lvm_cleanup_capture_groups; return 1; }
    # Later savePartition calls still need the frozen manifest to recognize
    # every PV, but payload staging is no longer needed after publication.
    rootpxe_lvm_cleanup_capture_stage
    rootpxe_lvm_captured=yes; export rootpxe_lvm_captured
}

rootpxe_lvm_capture_group_for_partition() {
    local wanted="$1" line number _ _ _ vg _ _ _ _ facts lvfacts
    [[ $wanted =~ ^[1-9][0-9]*$ ]] || return 1
    if [[ ${rootpxe_lvm_group_dispatch:-no} == yes && -r ${rootpxe_lvm_groups_file:-} ]]; then
        while IFS= read -r line; do
            IFS='|' read -r number _ _ vg _ _ _ _ _ facts lvfacts <<<"$line"
            [[ $number == "$wanted" && -r $facts && -r $lvfacts ]] && { printf '%s|%s|%s\n' "$facts" "$lvfacts" "$vg"; return 0; }
        done <"$rootpxe_lvm_groups_file"
        return 1
    fi
    [[ ${rootpxe_lvm_active:-no} == yes && ${rootpxe_lvm_pv_number:-} == "$wanted" && -r ${rootpxe_lvm_facts_file:-} && -r ${rootpxe_lvm_lv_facts_file:-} ]] || return 1
    printf '%s|%s|%s\n' "$rootpxe_lvm_facts_file" "$rootpxe_lvm_lv_facts_file" "$rootpxe_lvm_vg_name"
}

# Capture-time growth facts are deliberately read-only.  The deployment
# contract uses these facts to decide whether a layout mode may alter a
# partition; a probe failure is conservative and never fails capture itself.
rootpxe_capture_partition_growth_facts() {
    local part="$1" fs="${2,,}" logical_sector="$3" variant="" fat_block_size="" btrfs_show="" devid_count
    case "$fs" in
        ext2|ext3|ext4|xfs|ntfs|f2fs|swap)
            printf 'true|\n'
            ;;
        btrfs)
            command -v btrfs >/dev/null 2>&1 || { printf 'false|\n'; return 0; }
            btrfs_show=$(btrfs filesystem show --raw "$part" 2>/dev/null) || { printf 'false|\n'; return 0; }
            devid_count=$(awk '/^[[:space:]]*Total devices[[:space:]]+1([[:space:]]|$)/ { single=1 } /^[[:space:]]*devid[[:space:]]+[0-9]+[[:space:]]/ { count++; if ($2 != 1) invalid=1 } tolower($0) ~ /(^|[[:space:]])missing([[:space:]]|$)/ { missing=1 } END { if (single && count == 1 && !invalid && !missing) print count }' <<<"$btrfs_show")
            [[ $devid_count == 1 ]] && printf 'true|\n' || printf 'false|\n'
            ;;
        vfat|fat)
            if ! variant=$(blkid -p -s VERSION -o value "$part" 2>/dev/null); then variant=""; fi
            variant=${variant//$'\r'/}; variant=${variant//$'\n'/}
            case "$variant" in FAT12|FAT16|FAT32) ;; *) variant="" ;; esac
            if ! fat_block_size=$(blkid -p -s BLOCK_SIZE -o value "$part" 2>/dev/null); then fat_block_size=""; fi
            fat_block_size=${fat_block_size//$'\r'/}; fat_block_size=${fat_block_size//$'\n'/}
            [[ $variant == FAT32 && $logical_sector == 512 && $fat_block_size == 512 ]] && printf 'true|%s\n' "$variant" || printf 'false|%s\n' "$variant"
            ;;
        *)
            printf 'false|\n'
            ;;
    esac
}

# Captured n-type images carry a compact, canonical partition fact record.
# It is generated only after all image writers and finalization succeeded.
rootpxe_build_original_schema() {
    local disk="$1" capture_path="$2" original lvm_fragment=""
    original="$capture_path/d1.partitions"
    local logical physical disk_bytes parts_file facts_file schema_table
    local -a lvm_jq_args=()
    [[ -r $original ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    [[ -r "$capture_path/d1.lvm.schema.json" ]] && lvm_fragment="$capture_path/d1.lvm.schema.json"
    [[ -n $lvm_fragment ]] && lvm_jq_args=(--rawfile lvm "$lvm_fragment")
    logical=$(blockdev --getss "$disk" 2>/dev/null) || return 1
    physical=$(blockdev --getpbsz "$disk" 2>/dev/null || printf '%s' "$logical")
    disk_bytes=$(blockdev --getsize64 "$disk" 2>/dev/null) || return 1
    [[ $logical =~ ^[0-9]+$ && $physical =~ ^[0-9]+$ && $disk_bytes =~ ^[0-9]+$ ]] || return 1
    schema_table=$(awk '/^label:/{print tolower($2); exit}' "$original")
    [[ $schema_table == dos ]] && schema_table=mbr
    parts_file=$(mktemp /tmp/rootpxe-schema-parts.XXXXXX) || return 1
    facts_file=$(mktemp /tmp/rootpxe-schema-facts.XXXXXX) || { rm -f "$parts_file"; return 1; }
    chmod 600 "$parts_file" "$facts_file"
    awk -v image="$capture_path" -v disk="$disk" '
        function is_extended(value, normalized) {
          normalized=tolower(value); sub(/^0x/,"",normalized)
          return normalized=="5" || normalized=="f" || normalized=="85"
        }
        /^label:/{label=$2} /^sector-size:/{sector=$2}
        /start=/ {
          dev=$1; n=dev; sub(/^.*[^0-9]/,"",n)
          split($0,a,","); start=a[1]; sub(/.*start=[[:space:]]*/,"",start)
          size=a[2]; sub(/.*size=[[:space:]]*/,"",size)
          type=a[3]; sub(/.*(type|Id)=[[:space:]]*/,"",type)
          numbers[n]=1; starts[n]=start; sizes[n]=size; types[n]=type
          flags[n]=(index($0,"bootable") ? "boot" : "-")
          if (tolower(label)=="dos" && is_extended(type)) { extended_count++; extended_number=n }
        }
        END {
          if (tolower(label)=="dos") {
            if (extended_count > 1) exit 40
            if (extended_count == 1) {
              ext_start=starts[extended_number]; ext_end=ext_start+sizes[extended_number]
            }
            for (n in numbers) if ((n+0) >= 5) {
              if (extended_count != 1) exit 41
              if (starts[n] < ext_start+2 || starts[n]+sizes[n] > ext_end) exit 42
              for (m in numbers) if ((m+0) >= 5 && (m+0)!=(n+0) && starts[m] < starts[n]) {
                if (starts[n] < starts[m]+sizes[m]+2) exit 43
              }
            }
          }
          for (n in numbers) {
            kind="primary"; parent="-"; artifact=image "/d1p" n ".img"
            if (tolower(label)=="dos" && is_extended(types[n])) { kind="extended"; artifact="-" }
            else if (tolower(label)=="dos" && (n+0) >= 5) { kind="logical"; parent=extended_number }
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", n,starts[n],sizes[n],types[n],label,artifact,flags[n],kind,parent
          }
        }' "$original" >"$parts_file" || { rm -f "$parts_file" "$facts_file"; return 1; }
    local schema_version=1 sorted_parts=""
    if [[ $schema_table == mbr ]] && awk -F'\t' '$8 == "extended" || $8 == "logical" { found=1 } END { exit(found ? 0 : 1) }' "$parts_file"; then
        # v2 explicitly promises numeric order because sfdisk must see an
        # extended container before p5+; leave v1 row order/hash untouched.
        sorted_parts=$(mktemp /tmp/rootpxe-schema-parts-sorted.XXXXXX) || { rm -f "$parts_file" "$facts_file"; return 1; }
        sort -n -k1,1 "$parts_file" >"$sorted_parts" || { rm -f "$parts_file" "$facts_file" "$sorted_parts"; return 1; }
        mv "$sorted_parts" "$parts_file" || { rm -f "$parts_file" "$facts_file" "$sorted_parts"; return 1; }
        schema_version=2
    fi
    # LVM layout metadata is carried by the outer Schema v2 even on GPT/ordinary MBR.
    # The v1 decoder intentionally treats extensions as opaque, so emitting
    # it as v1 would lose the LVM contract at task snapshot creation.
    [[ -n $lvm_fragment ]] && schema_version=2
    while IFS=$'\t' read -r part_number part_start part_size part_type part_label artifact flags part_kind parent_number; do
        local part_path fs uuid partuuid resizable fs_variant growth_facts
        [[ $artifact == - ]] && artifact=""
        [[ $flags == - ]] && flags=""
        [[ $parent_number == - ]] && parent_number=""
        if [[ $part_kind == extended ]]; then
            printf '%s\t\t\t\t%s\t%s\t%s\n' "$part_number" "$flags" "$part_kind" "$parent_number" >>"$facts_file"
            continue
        fi
        if [[ $disk == *[0-9] ]]; then part_path="${disk}p${part_number}"; else part_path="${disk}${part_number}"; fi
        fs=$(blkid -s TYPE -o value "$part_path" 2>/dev/null | tr -d '\r\n')
        uuid=$(blkid -s UUID -o value "$part_path" 2>/dev/null | tr -d '\r\n')
        partuuid=$(blkid -s PARTUUID -o value "$part_path" 2>/dev/null | tr -d '\r\n')
        [[ $fs != *$'\t'* && $uuid != *$'\t'* && $partuuid != *$'\t'* ]] || { rm -f "$parts_file" "$facts_file"; return 1; }
        local is_lvm_pv=no
        if [[ -n $lvm_fragment ]] && jq -e --argjson number "$part_number" '.pvs[]? | select(.partitionNumber == $number)' "$lvm_fragment" >/dev/null 2>&1; then
            is_lvm_pv=yes
        fi
        # FOG/PXEOS preserves swap UUID data separately in d1.original.swapuuids
        # and does not create d1pN.img. It is a protected fact, not a missing
        # payload error.
        [[ $is_lvm_pv == yes || $fs == swap || -f $artifact || -f "${artifact}.000" ]] || { rm -f "$parts_file" "$facts_file"; return 1; }
        growth_facts=$(rootpxe_capture_partition_growth_facts "$part_path" "$fs" "$logical")
        IFS='|' read -r resizable fs_variant <<<"$growth_facts"
        [[ $resizable == true ]] || resizable=false
        [[ $fs_variant != *$'\t'* ]] || { rm -f "$parts_file" "$facts_file"; return 1; }
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$part_number" "$fs" "$uuid" "$partuuid" "$flags" "$part_kind" "$parent_number" "$resizable" "$fs_variant" >>"$facts_file"
    done <"$parts_file"
    rootpxe_original_schema_file=$(mktemp /tmp/rootpxe-original-schema.XXXXXX) || { rm -f "$parts_file" "$facts_file"; return 1; }
    chmod 600 "$rootpxe_original_schema_file"
    jq -n --arg table "$schema_table" \
        --argjson version "$schema_version" --argjson disk "$disk_bytes" --argjson logical "$logical" --argjson physical "$physical" \
        --rawfile rows "$parts_file" --rawfile facts "$facts_file" "${lvm_jq_args[@]}" '
          def factmap: ($facts | split("\n") | map(select(length>0)|split("\t")|{key:.[0],value:{fs:.[1],uuid:.[2],partuuid:.[3],flags:(.[4]|split(",")|map(select(length>0))),resizable:((.[7] // "false") == "true"),fsVariant:(.[8] // "")}}) | from_entries);
          def mbrtype($type): ($type|ascii_downcase|sub("^0x";"") | "0x" + .);
          def role($type;$flags;$fs): if $fs == "swap" then "swap"
             elif (($type|ascii_downcase) == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" or ($type|ascii_downcase) == "ef" or ($type|ascii_downcase) == "0xef") then "efi"
             elif ($type|ascii_downcase) == "e3c9e316-0b5c-4db8-817d-f92df00215ae" then "msr"
             elif (($type|ascii_downcase) == "de94bba4-06d1-4d40-a16a-bfd50179d6ac" or ($type|ascii_downcase) == "27" or ($type|ascii_downcase) == "0x27") then "recovery"
             elif ($type|ascii_downcase) == "21686148-6449-6e6f-744e-656564454649" or ($flags|index("boot")) then "boot"
             elif (($type|ascii_downcase) == "e6d6d379-f507-44c2-a23c-238f2a3df928" or ($type|ascii_downcase) == "8e" or ($type|ascii_downcase) == "0x8e") then "lvm_pv"
             else "data" end;
          # `$ARGS.named` keeps the non-LVM case valid without declaring a
          # jq variable that was never supplied by --rawfile.
          (if ($ARGS.named.lvm // "")|length > 0 then ($ARGS.named.lvm|fromjson) else null end) as $lvmdata |
          (factmap) as $facts |
          ($rows|split("\n")|map(select(length>0)|split("\t")|
            . as $row | ($facts[$row[0]] // {fs:"",uuid:"",partuuid:"",flags:[],resizable:false,fsVariant:""}) as $fact |
            (($row[0]|tonumber)) as $number |
            (if $row[7] == "extended" then "extended_container" elif ($lvmdata != null and ([$lvmdata.pvs[]|select(.partitionNumber == $number)]|length) == 1) then "lvm_pv" else role($row[3];$fact.flags;$fact.fs) end) as $role |
            {number:$number,startSectors:($row[1]|tonumber),originalSectors:($row[2]|tonumber),minSectors:($row[2]|tonumber),typeGuid:(if $version == 2 and $table == "mbr" then mbrtype($row[3]) else $row[3] end),flags:$fact.flags,role:$role,resizable:(if $role == "lvm_pv" then ($lvmdata != null and ([$lvmdata.pvs[]|select(.partitionNumber == $number)]|length) == 1) else $fact.resizable end),fs:$fact.fs,uuid:$fact.uuid,partuuid:$fact.partuuid,artifact:(if $role == "swap" or $role == "lvm_pv" or $row[7] == "extended" then "" else ($row[5]|split("/")|last) end),_kind:(if $version == 2 and $row[7] == "" then "primary" else $row[7] end),_parent:($row[8] // "")} + (if (($fact.fs == "vfat" or $fact.fs == "fat") and $fact.fsVariant != "") then {fsVariant:$fact.fsVariant} else {} end))) as $base |
          (if $version == 2 then
            $base as $all | $base | map(. as $part | . + {
              kind:$part._kind
            } + (if $part._kind == "logical" then {parentNumber:($part._parent|tonumber)}
                 elif $part._kind == "extended" then
                   {logicalNumbers:[$all[] | select(._kind == "logical" and ._parent == ($part.number|tostring)) | .number],ebrReservedSectors:2}
                 else {} end) | del(._kind,._parent))
          else $base | map(del(._kind,._parent)) end) as $parts |
          ({version:$version,partitionTable:$table,originalDiskBytes:$disk,logicalSectorBytes:$logical,physicalSectorBytes:$physical,minDeployBytes:$disk,partitions:$parts} + (if $lvmdata == null then {} else {lvm:$lvmdata} end))' >"$rootpxe_original_schema_file" || { rm -f "$parts_file" "$facts_file" "$rootpxe_original_schema_file"; return 1; }
    rm -f "$parts_file" "$facts_file"
    jq -e '
      def base:
        .logicalSectorBytes as $logicalSectorBytes |
        .originalDiskBytes as $originalDiskBytes |
        (($logicalSectorBytes|type) == "number" and $logicalSectorBytes > 0) and
        ((.partitions|type) == "array" and (.partitions|length) > 0) and
        ([.partitions[].number] as $numbers | ($numbers | unique | length) == ($numbers | length)) and
        ([.partitions[] | select(.startSectors < 0 or .originalSectors <= 0 or .minSectors != .originalSectors or (.startSectors + .originalSectors) * $logicalSectorBytes > $originalDiskBytes)] | length == 0);
      if .version == 1 then
        (.partitionTable == "gpt" or .partitionTable == "mbr") and base
      elif .version == 2 then
        base and
        (if .partitionTable == "gpt" then
           ([.partitions[] | select(.kind != "primary")] | length) == 0
         elif .partitionTable == "mbr" then
           (([.partitions[] | select(.kind == "extended")] | length) == 0) or
           (([.partitions[] | select(.kind == "extended")] | length) == 1 and
            ([.partitions[] | select(.kind == "extended" and (.number < 1 or .number > 4 or .role != "extended_container" or .artifact != "" or .resizable != false or .ebrReservedSectors != 2 or has("parentNumber")))] | length) == 0 and
            ([.partitions[] | select(.kind == "logical" and (.number < 5 or (.parentNumber|type) != "number" or has("ebrReservedSectors") or has("logicalNumbers")))] | length) == 0)
         else false end) and
        (if has("lvm") then
          .lvm as $l | ($l.pvs|type) == "array" and ($l.vgs|type) == "array" and
          ($l.version == 1 and $l.captureMode == "per_lv" and $l.resizePolicy == "grow_only" and
           ($l.pvs|length) > 0 and ($l.vgs|length) == ($l.pvs|length) and
           ([$l.pvs[].partitionNumber]|unique|length) == ($l.pvs|length) and
           ([$l.pvs[].uuid]|unique|length) == ($l.pvs|length) and
           ([$l.vgs[].uuid]|unique|length) == ($l.vgs|length) and
           ([$l.vgs[].name]|unique|length) == ($l.vgs|length) and
           ([$l.vgs[]|.lvs[]|.uuid]|unique|length) == ([$l.vgs[]|.lvs[]]|length) and
           (. as $schema | all($l.pvs[]; . as $pv | ([$l.vgs[]|select(.uuid == $pv.vgUuid and .pvPartitionNumbers == [$pv.partitionNumber])]|length) == 1)))
         else true end)
      else false end' "$rootpxe_original_schema_file" >/dev/null || { rm -f "$rootpxe_original_schema_file"; return 1; }
    export rootpxe_original_schema_file
}

# Partition inventory is a read-only capture fact.  It intentionally does not
# reuse the n-type Schema/Layout contract: fixed images may contain several
# disks and must never acquire editable deployment semantics merely because
# their partition tables are displayed in RootPXE.
rootpxe_build_partition_inventory_disk() {
    local disk="$1" partitions_file="$2" disk_number="$3" rows enriched table logical physical bytes part_number part_start part_size part_type part_path fs uuid partuuid
    command -v jq >/dev/null 2>&1 || return 1
    logical=$(blockdev --getss "$disk" 2>/dev/null) || return 1
    physical=$(blockdev --getpbsz "$disk" 2>/dev/null || printf '%s' "$logical")
    bytes=$(blockdev --getsize64 "$disk" 2>/dev/null) || return 1
    [[ $disk_number =~ ^[1-9][0-9]*$ && $logical =~ ^[1-9][0-9]*$ && $physical =~ ^[1-9][0-9]*$ && $bytes =~ ^[1-9][0-9]*$ ]] || return 1
    table=none
    if [[ -r $partitions_file ]]; then
        table=$(awk '/^label:/{print tolower($2); exit}' "$partitions_file")
        [[ $table == dos ]] && table=mbr
        [[ $table == gpt || $table == mbr ]] || return 1
    fi
    rows=$(mktemp /tmp/rootpxe-inventory-rows.XXXXXX) || return 1
    chmod 600 "$rows" || { rm -f "$rows"; return 1; }
    if [[ $table != none ]]; then
        awk '
          /start=/ {
            dev=$1; n=dev; sub(/^.*[^0-9]/,"",n)
            split($0,a,","); start=a[1]; sub(/.*start=[[:space:]]*/,"",start)
            size=a[2]; sub(/.*size=[[:space:]]*/,"",size)
            type=a[3]; sub(/.*(type|Id)=[[:space:]]*/,"",type)
            if (n !~ /^[1-9][0-9]*$/ || start !~ /^[0-9]+$/ || size !~ /^[1-9][0-9]*$/) exit 1
            printf "%s\t%s\t%s\t%s\n", n,start,size,type
          }' "$partitions_file" >"$rows" || { rm -f "$rows"; return 1; }
    fi
    enriched=$(mktemp /tmp/rootpxe-inventory-facts.XXXXXX) || { rm -f "$rows"; return 1; }
    chmod 600 "$enriched" || { rm -f "$rows" "$enriched"; return 1; }
    while IFS=$'\t' read -r part_number part_start part_size part_type; do
        if [[ $disk == *[0-9] ]]; then part_path="${disk}p${part_number}"; else part_path="${disk}${part_number}"; fi
        fs=$(blkid -s TYPE -o value "$part_path" 2>/dev/null | tr -d '\r\n')
        uuid=$(blkid -s UUID -o value "$part_path" 2>/dev/null | tr -d '\r\n')
        partuuid=$(blkid -s PARTUUID -o value "$part_path" 2>/dev/null | tr -d '\r\n')
        [[ $fs != *$'\t'* && $uuid != *$'\t'* && $partuuid != *$'\t'* ]] || { rm -f "$rows" "$enriched"; return 1; }
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$part_number" "$part_start" "$part_size" "$part_type" "$fs" "$uuid" "$partuuid" >>"$enriched" || { rm -f "$rows" "$enriched"; return 1; }
    done <"$rows"
    mv "$enriched" "$rows" || { rm -f "$rows" "$enriched"; return 1; }
    jq -cn --argjson number "$disk_number" --arg device "$disk" --arg table "$table" \
        --argjson bytes "$bytes" --argjson logical "$logical" --argjson physical "$physical" --rawfile rows "$rows" '
          {number:$number,sourceDevice:$device,partitionTable:$table,originalDiskBytes:$bytes,logicalSectorBytes:$logical,physicalSectorBytes:$physical,
           partitions:($rows|split("\n")|map(select(length>0)|split("\t")|{number:(.[0]|tonumber),startSectors:(.[1]|tonumber),originalSectors:(.[2]|tonumber),typeGuid:.[3],fs:.[4],uuid:.[5],partuuid:.[6]}))}'
    local result=$?
    rm -f "$rows"
    return $result
}

# `$4` is the already permitted, fixed capture disk list used by mpa.  It is
# deliberately not re-filtered here: skipping a disk after payload and permit
# planning would shift dN numbering and make the saved inventory describe a
# different source set.
rootpxe_build_partition_inventory() {
    local capture_path="$1" image_type="$2" primary_disk="$3" all_disks="$4" inventory_rows disk disk_number=1 partitions_file
    command -v jq >/dev/null 2>&1 || return 1
    inventory_rows=$(mktemp /tmp/rootpxe-inventory-disks.XXXXXX) || return 1
    chmod 600 "$inventory_rows" || { rm -f "$inventory_rows"; return 1; }
    if [[ $image_type == mpa ]]; then
        for disk in $all_disks; do
            rootpxe_verify_disk_permit_binding "$disk" capture_read_write || { rm -f "$inventory_rows"; return 1; }
            getPartitions "$disk"
            [[ -n ${parts:-} ]] || { rm -f "$inventory_rows"; return 1; }
            partitions_file="$capture_path/d${disk_number}.partitions"
            rootpxe_build_partition_inventory_disk "$disk" "$partitions_file" "$disk_number" >>"$inventory_rows" || { rm -f "$inventory_rows"; return 1; }
            disk_number=$((disk_number + 1))
        done
    else
        # dd can image an intentionally unpartitioned disk.  A missing
        # d1.partitions is represented as table=none and an empty partition
        # list, while other image types require their captured table.
        partitions_file="$capture_path/d1.partitions"
        if [[ $image_type != dd && ! -r $partitions_file ]]; then rm -f "$inventory_rows"; return 1; fi
        rootpxe_build_partition_inventory_disk "$primary_disk" "$partitions_file" 1 >>"$inventory_rows" || { rm -f "$inventory_rows"; return 1; }
    fi
    [[ -s $inventory_rows ]] || { rm -f "$inventory_rows"; return 1; }
    rootpxe_partition_inventory_file=$(mktemp /tmp/rootpxe-partition-inventory.XXXXXX) || { rm -f "$inventory_rows"; return 1; }
    chmod 600 "$rootpxe_partition_inventory_file"
    jq -n --rawfile disks "$inventory_rows" '{version:1,disks:($disks|split("\n")|map(select(length>0)|fromjson))}' >"$rootpxe_partition_inventory_file" || { rm -f "$inventory_rows" "$rootpxe_partition_inventory_file"; unset rootpxe_partition_inventory_file; return 1; }
    rm -f "$inventory_rows"
    # Optional presentation facts must never invalidate the already verified
    # physical inventory that capture and restore rely on.
    if declare -F rootpxe_display_metadata_merge_inventory >/dev/null 2>&1; then
        rootpxe_display_metadata_merge_inventory "$rootpxe_partition_inventory_file" || rootpxe_console_message WARN 'Capture display metadata could not be merged; continuing with physical inventory only.'
    fi
    jq -e '.version == 1 and ((.disks|type) == "array" and (.disks|length) > 0) and ([.disks[] | select(.number < 1 or (.partitionTable != "gpt" and .partitionTable != "mbr" and .partitionTable != "none") or .originalDiskBytes <= 0 or .logicalSectorBytes <= 0 or .physicalSectorBytes < .logicalSectorBytes or (.partitionTable == "none" and (.partitions|length) != 0))] | length == 0)' "$rootpxe_partition_inventory_file" >/dev/null || { rm -f "$rootpxe_partition_inventory_file"; unset rootpxe_partition_inventory_file; return 1; }
    export rootpxe_partition_inventory_file
}

rootpxe_cleanup_deployment_partition_file() {
    local partition_file="${rootpxe_deployment_partition_file:-}" partition_dir=""
    case "$partition_file" in
        /tmp/rootpxe-deployment-layout.*/d1.deployment.partitions)
            partition_dir=$(dirname "$partition_file")
            rm -f -- "$partition_file"
            rmdir -- "$partition_dir" >/dev/null 2>&1 || true
            ;;
    esac
    unset rootpxe_deployment_partition_file
}

rootpxe_register_derived_layout_file() {
    local path="$1" identity
    [[ $path == /tmp/rootpxe-resolved-layout.* || $path == /tmp/rootpxe-resolved-lvm.* ]] || return 1
    [[ -f $path && ! -L $path && -O $path ]] || return 1
    identity=$(stat -c '%d:%i' -- "$path") || return 1
    [[ $identity =~ ^[0-9]+:[0-9]+$ ]] || return 1
    if [[ $(declare -p rootpxe_derived_layout_files 2>/dev/null) != 'declare -A '* || ${rootpxe_derived_layout_owner_pid:-} != "$BASHPID" ]]; then
        unset rootpxe_derived_layout_files
        declare -gA rootpxe_derived_layout_files=()
        rootpxe_derived_layout_owner_pid=$BASHPID
    fi
    export -n rootpxe_derived_layout_files rootpxe_derived_layout_owner_pid
    rootpxe_derived_layout_files[$path]=$identity
}
rootpxe_cleanup_derived_layout_files() {
    local path identity
    [[ $(declare -p rootpxe_derived_layout_files 2>/dev/null) == 'declare -A '* && ${rootpxe_derived_layout_owner_pid:-} == "$BASHPID" ]] || return 0
    for path in "${!rootpxe_derived_layout_files[@]}"; do
        identity=${rootpxe_derived_layout_files[$path]}
        [[ -f $path && ! -L $path && -O $path && $(stat -c '%d:%i' -- "$path" 2>/dev/null) == "$identity" ]] || continue
        rm -f -- "$path"
    done
    unset rootpxe_derived_layout_files rootpxe_derived_layout_owner_pid
}
rootpxe_cleanup_task_json() {
    rootpxe_cleanup_derived_layout_files
    rootpxe_cleanup_deployment_partition_file
    rm -f -- "${deploymentLayoutFile:-}" "${originalSchemaFile:-}" "${partitionInventoryFile:-}" "${rootpxe_original_schema_file:-}" "${rootpxe_partition_inventory_file:-}" "${rootpxe_display_metadata_file:-}"
    if [[ -n ${deploymentIdentityPolicyFile:-} && $deploymentIdentityPolicyFile == /tmp/pxeos.deployment-identity-policy.json && -f $deploymentIdentityPolicyFile && ! -L $deploymentIdentityPolicyFile ]]; then
        rm -f -- "$deploymentIdentityPolicyFile"
    fi
    rootpxe_cloud_init_cleanup_private || return 1
    unset deploymentLayoutFile originalSchemaFile partitionInventoryFile partitionInventoryHash rootpxe_original_schema_file rootpxe_partition_inventory_file rootpxe_display_metadata_file rootpxe_display_metadata_identities deploymentIdentityPolicyFile
    unset rootpxe_resolved_layout_file rootpxe_resolved_lvm_layout_file
}

rootpxe_cleanup_session() {
    if [[ ${rootpxe_capture_direct:-no} == yes ]]; then rootpxe_capture_direct_stop_ack || true; fi
    if [[ -n ${rootpxe_storage_workspace:-} ]] && declare -F rootpxe_storage_quiesce >/dev/null 2>&1; then rootpxe_storage_quiesce; fi
    rootpxe_cleanup_smb_credentials
    rootpxe_cleanup_task_json
    if declare -F rootpxe_deployment_identity_cleanup_private >/dev/null 2>&1; then
        rootpxe_deployment_identity_cleanup_private
    fi
    if declare -F rootpxe_deployment_identity_cleanup_plan >/dev/null 2>&1; then
        rootpxe_deployment_identity_cleanup_plan
    fi
}

# Resolve a task snapshot only; editing an image default can never alter this
# file. Percentage and remaining space use the deployable data area after
# front/end reservations; remaining is rounded down to 256 KiB so it cannot
# grow beyond the verified target boundary.
rootpxe_canonical_json_hash() {
    local json_file="$1" canonical
    [[ -r $json_file ]] || return 1
    # Go canonicalJSON hashes exactly jq's compact sorted JSON bytes, without
    # jq's presentation newline. Command substitution removes that newline;
    # printf deliberately does not add one back.
    canonical=$(jq -cS . "$json_file") || return 1
    printf '%s' "$canonical" | sha256sum | awk '{print $1}'
}

# util-linux's DOS writer has a finite partition-number table.  Validate this
# independently of the target capacity, both before a permit and again just
# before sfdisk receives the resolved layout.
rootpxe_validate_partition_lba_contract() {
    local table="$1" file="$2" size_field="$3"
    [[ $table == mbr || $table == gpt ]] || return 1
    rootpxe_lvm_json_jq -e --arg table "$table" --arg size "$size_field" '
      def posint: (type == "number") and (floor == .) and (. >= 1);
      # jq numbers are IEEE-754 doubles.  Keep GPT geometry inside the exact
      # JSON integer range; the 32-bit DOS limits apply only to MBR.
      def safeint: (type == "number") and (floor == .) and (. >= 0) and (. <= 9007199254740991);
      def lba32: safeint and (. <= 4294967295);
      def extent: .[$size] as $value | ($value | posint) and ($value <= 9007199254740991);
      def ends32: .startSectors as $start | .[$size] as $length |
        ($start | lba32) and ($length | posint) and ($length <= 4294967295) and
        ($start <= 4294967295 - ($length - 1));
      def normalized_type:
        (.typeGuid // .type // "") | tostring | ascii_downcase | sub("^0x"; "") | sub("^0+"; "");
      def extended_type: normalized_type | IN("5", "f", "85");
      (if type == "object" then .partitions
       elif type == "array" then .
       else null end) as $parts |
      ($parts | type == "array" and length > 0 and
       all(.[]; . as $part | ($part.number | posint) and
         (if $table == "mbr" then ($part | ends32) else (($part.startSectors | posint) and ($part.startSectors <= 9007199254740991) and ($part | extent)) end)) and
       ([$parts[].number] | unique | length) == ($parts | length)) and
      if $table == "gpt" then
        ($parts | length <= 128 and all(.[]; .number <= 128 and
          ((.kind // "") | IN("extended", "logical") | not) and (extended_type | not)))
      else
        ($parts | all(.[]; .number <= 60)) and
        if ([$parts[] | select(has("kind"))] | length) == 0 then
          ($parts | all(.[]; .number <= 4 and (extended_type | not)))
        else
          ([$parts[] | select(.kind == "extended")] ) as $extended |
          ([$parts[] | select(.kind == "logical")] ) as $logical |
          ($parts | all(.[];
            if .kind == "primary" then (.number <= 4 and (extended_type | not))
            elif .kind == "extended" then (.number <= 4 and extended_type)
            elif .kind == "logical" then (.number >= 5 and .number <= 60 and (extended_type | not) and (.parentNumber | posint and . <= 4))
            else false end)) and
          (($extended | length) <= 1) and
          (if ($logical | length) == 0 then ($extended | length) == 0
           else ($extended | length) == 1 and
                all($logical[]; .parentNumber == $extended[0].number) and
                # The kernel reconstructs logical partition numbers from the
                # EBR chain in sequence.  A sparse set would be renumbered by
                # the writer, invalidating the frozen partition identity.
                ([$logical[] | .number] | sort) == [range(5; 5 + ($logical | length))]
           end)
        end
      end
    ' "$file" >/dev/null
}

# sfdisk GPT entries are 128 bytes each.  The backup entry array and one
# header occupy the end of the target, independently of first-lba alignment.
# Share this calculation between permit-time validation and the table writer.
rootpxe_gpt_backup_sectors() {
    local template="$1" logical="$2" entries
    [[ -r $template && $logical =~ ^[1-9][0-9]*$ ]] || return 1
    entries=$(awk '
      /^table-length:/ { if (++count != 1 || $2 !~ /^[1-9][0-9]*$/) bad=1; entries=$2+0 }
      /start=/ { number=$1; sub(/^.*[^0-9]/,"",number); number+=0; if (number > maximum) maximum=number }
      END {
        if (!count) entries=(maximum > 128 ? maximum : 128)
        if (bad || entries < maximum || entries > 2147483647) exit 1
        printf "%.0f\n", entries
      }' "$template") || return 1
    printf '%s\n' "$(((entries * 128 + logical - 1) / logical + 1))"
}

rootpxe_validate_deployment_layout() {
    local disk="$1" schema_file="$2" layout_file="$3" template="${4:-}" schema_logical target_bytes target_sectors source_hash layout_hash gpt_backup_sectors=0 template_first_lba=0 plan_json_file plan_ok plan_reason plan_req plan_tgt plan_fail_basis
    rootpxe_layout_validation_code=""
    rootpxe_layout_validation_reason=""
    rootpxe_layout_validation_extra=""
    rootpxe_resolved_layout_basis=""
    rootpxe_resolved_layout_min_target_bytes=""
    export rootpxe_layout_validation_code rootpxe_layout_validation_reason rootpxe_layout_validation_extra rootpxe_resolved_layout_basis rootpxe_resolved_layout_min_target_bytes
    [[ -r $schema_file && -r $layout_file ]] || return 1
    [[ ${schemaHash:-} =~ ^[a-fA-F0-9]{64}$ ]] || return 1
    source_hash=$(rootpxe_canonical_json_hash "$schema_file") || return 1
    [[ $schemaHash == "$source_hash" ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    local schema_table
    schema_table=$(jq -er '.partitionTable' "$schema_file" 2>/dev/null) || return 1
    rootpxe_validate_partition_lba_contract "$schema_table" "$schema_file" originalSectors || return 1
    # MBR extended containers use derived geometry and EBR reconstruction;
    # they are not independently resizable filesystems.
    jq -e '([.partitions[] | select(.role == "other")] | length) == 0' "$schema_file" >/dev/null 2>&1 || return 1
    # Schema sectors are expressed in the source image's logical sector unit.
    # Target 4Kn/512e geometry must therefore be converted through bytes, not
    # by incorrectly substituting target --getss into source-sector fields.
    schema_logical=$(jq -er '.logicalSectorBytes' "$schema_file" 2>/dev/null) || return 1
    target_bytes=$(blockdev --getsize64 "$disk" 2>/dev/null) || return 1
    [[ $schema_logical =~ ^[1-9][0-9]*$ && $target_bytes =~ ^[1-9][0-9]*$ ]] || return 1
    # 准入依据最终分区布局；捕获整盘容量和 minDeployBytes 保持不变，
    # 不再作为目标盘下限。每个分区、PV、LV 仍不得缩小。
    if [[ $schema_table == gpt && -n $template ]]; then
        gpt_backup_sectors=$(rootpxe_gpt_backup_sectors "$template" "$schema_logical") || return 1
        template_first_lba=$(awk '/^first-lba:/{print $2; count++} END{if(count != 1) exit 1}' "$template") || return 1
        [[ $template_first_lba =~ ^[1-9][0-9]*$ ]] || return 1
    fi
    if (( target_bytes % schema_logical != 0 )); then
        rootpxe_layout_validation_code=LOGICAL_SECTOR_MISMATCH
        rootpxe_layout_validation_reason=sector_alignment_failed
        return 1
    fi
    target_sectors=$(( target_bytes / schema_logical ))
    [[ ${schemaRevision:-} =~ ^[1-9][0-9]*$ ]] || return 1
    layout_hash=$(jq -er '.schemaHash // empty' "$layout_file" 2>/dev/null) || return 1
    [[ $layout_hash == "$schemaHash" ]] || return 1
    rootpxe_resolved_layout_file=$(mktemp /tmp/rootpxe-resolved-layout.XXXXXX) || return 1
    chmod 600 "$rootpxe_resolved_layout_file" && rootpxe_register_derived_layout_file "$rootpxe_resolved_layout_file" || { rm -f -- "$rootpxe_resolved_layout_file"; unset rootpxe_resolved_layout_file; return 1; }
    plan_json_file=$(mktemp /tmp/rootpxe-layout-plan.XXXXXX) || { rm -f -- "$rootpxe_resolved_layout_file"; unset rootpxe_resolved_layout_file; return 1; }
    chmod 600 "$plan_json_file" || { rm -f -- "$plan_json_file" "$rootpxe_resolved_layout_file"; unset rootpxe_resolved_layout_file; return 1; }
    jq -n --slurpfile schema "$schema_file" --slurpfile layout "$layout_file" \
        --argjson target "$target_sectors" --argjson logical "$schema_logical" --argjson gptBackup "$gpt_backup_sectors" --argjson firstLBA "$template_first_lba" '
          def align_up($n;$a): ((($n + $a - 1) / $a)|floor) * $a;
          def align_down($n;$a): (($n / $a)|floor) * $a;
          def verified_lvm_pv($p;$lvm):
            $lvm != null and $p.fs == "LVM2_member" and
            $lvm.version == 1 and $lvm.captureMode == "per_lv" and $lvm.resizePolicy == "grow_only" and
            ($lvm.pvs|type) == "array" and ($lvm.vgs|type) == "array" and
            ($lvm.pvs|length) > 0 and ($lvm.vgs|length) == ($lvm.pvs|length) and
            ([$lvm.pvs[].partitionNumber]|unique|length) == ($lvm.pvs|length) and
            ([$lvm.pvs[].uuid]|unique|length) == ($lvm.pvs|length) and
            ([$lvm.vgs[].uuid]|unique|length) == ($lvm.vgs|length) and
            ([$lvm.vgs[].name]|unique|length) == ($lvm.vgs|length) and
            ([$lvm.vgs[]|.lvs[]|.uuid]|unique|length) == ([$lvm.vgs[]|.lvs[]]|length) and
            ([$lvm.pvs[] | select(.partitionNumber == $p.number)] | length) == 1 and
            ($lvm as $all | [$all.pvs[] | select(.partitionNumber == $p.number)] | .[0] as $pv |
             ([$all.vgs[] | select(.uuid == $pv.vgUuid and .pvPartitionNumbers == [$p.number])] | length) == 1);
          def physical_growth_supported($p;$logical;$lvm):
            ($p.fs // "") as $fs |
            ($p.role // "") as $role |
            if (($p.kind // "") != "extended" and $p.fs == "swap" and $p.role == "swap"
                and (($p | has("artifact") | not) or $p.artifact == "")
                and (($p.uuid|type) == "string") and (($p.uuid | gsub("[[:space:]]"; "") | length) > 0)) then true
            elif $p.fs == "swap" or $p.role == "swap" then false
            elif $p.resizable != true then false
            elif $role == "lvm_pv" then verified_lvm_pv($p;$lvm)
            elif ($fs|IN("ext2","ext3","ext4","xfs","ntfs","f2fs","btrfs")) then true
            elif ($fs|IN("vfat","fat")) and $p.fsVariant == "FAT32" and $logical == 512 then true
            else false end;
          ($schema[0]) as $s | ($layout[0]) as $l |
          ($s.partitions|sort_by(.number)) as $sp |
          ($l.partitions // $l) as $lp |
          if ($lp|type) != "array" then error("layout partitions missing") else . end |
          if ([$lp[] | select(has("percentage"))] | length) != 0 then error("percentage mode is retired") else . end |
          if ([ $lp[].number ]|unique|length) != ($lp|length) then error("duplicate layout number") else . end |
          if ([ $sp[].number ]|sort) != ([ $lp[].number ]|sort) then error("layout identity mismatch") else . end |
          ($s.version == 2 and $s.partitionTable == "mbr" and any($sp[]; .kind == "extended")) as $mbrExtended |
          (if $mbrExtended then
             ([$sp[] | select(.kind == "extended")]) as $extendeds |
             if ($extendeds|length) != 1 then error("invalid extended container") else . end |
             ($extendeds[0]) as $extended |
             ([$lp[] | select(.number == $extended.number)]) as $extendedLayout |
             if ($extendedLayout|length) != 1 or $extendedLayout[0].mode != "derived" or ($extendedLayout[0]|has("fixedBytes")) then error("extended container must be derived") else . end |
             ([$sp[] | select(.kind == "logical")]) as $logicals |
             if ($logicals|length) == 0 or ([ $logicals[] | select(.parentNumber != $extended.number)]|length) != 0 then error("invalid logical parent") else . end |
             ([$sp[] | select(.kind == "primary" and .startSectors < ($extended.startSectors + $extended.originalSectors) and $extended.startSectors < (.startSectors + .originalSectors))] | length) as $primaryOverlaps |
             if $primaryOverlaps != 0 then error("primary overlaps extended container") else . end |
             $sp | map(select(.kind != "extended")) | sort_by([.startSectors, .number])
           else ($sp | sort_by([.startSectors, .number])) end) as $worksp |
          (if $mbrExtended then
             ([$sp[] | select(.kind == "extended")][0]) as $extended |
             ([$sp[] | select(.kind == "logical" and .parentNumber == $extended.number)] | length) * $extended.ebrReservedSectors
           else 0 end) as $ebrReservedTotal |
          ($sp|map(.startSectors)|min) as $front |
          (if $s.partitionTable == "gpt" then
             (if $gptBackup > 0 then $gptBackup else (((([128] + [$sp[].number]) | max) * 128 / $logical | ceil) + 1) end)
           else 0 end) as $backup |
          (1048576 / $logical | floor | if . < 1 then 1 else . end) as $maxTailAlign |
          ([(if $s.partitionTable == "gpt" then ([$front, $maxTailAlign] | min) else 0 end), $backup] | max) as $back |
          ($target - $front - $back - $ebrReservedTotal) as $available |
          (262144 / $logical | floor | if . < 1 then 1 else . end) as $alignment |
          [ $worksp[] as $p | ($lp[]|select(.number == $p.number)) as $o |
            ($o.mode // "original") as $mode |
            if (($mode|type) != "string" or ($mode|IN("original","fixed","remaining")|not)) then error("unknown mode") else . end |
            if $mode == "fixed" and ((($o.fixedBytes // null)|type) != "number" or ($o.fixedBytes <= 0)) then error("invalid fixed mode") else . end |
            if ($mode == "original" or $mode == "remaining") and ($o|has("fixedBytes")) then error("unexpected mode field") else . end |
            if $p.role == "lvm_pv" and ($mode|IN("original","fixed","remaining")|not) then error("invalid lvm pv mode") else . end |
            if $mode != "original" and (physical_growth_supported($p;$logical;($s.lvm // null))|not) then error("partition growth unsupported") else . end |
            if $mode == "fixed" and $o.fixedBytes < ($p.originalSectors * $logical) then error("original size violated") else . end |
            {p:$p,o:$o,mode:$mode} ] as $items |
          ([ $items[]|select(.mode == "remaining") ]|length) as $remainingCount |
          if $remainingCount > 1 then error("multiple remaining") else . end |
          def lv_min_sum($vg; $lvmItem):
            if ($lvmItem == null) then 0 else
              [ $vg.lvs[] as $lv |
                ([$lvmItem.volumes[]? | select(.uuid == $lv.uuid)] | .[0] // null) as $lvPlan |
                if ($lvPlan != null and $lvPlan.mode == "fixed") then ($lvPlan.fixedBytes // $lv.originalBytes)
                elif ($lvPlan != null and $lvPlan.mode == "remaining") then $lv.minBytes
                else $lv.originalBytes end
              ] | add // 0
            end;
          def lvm_pv_min_sectors($p):
            if ($s.version == 2 and $s.lvm != null and $p.role == "lvm_pv") then
              ([$s.lvm.pvs[]? | select(.partitionNumber == $p.number)] | .[0] // null) as $pv |
              (if $pv != null then ([$s.lvm.vgs[]? | select(.uuid == $pv.vgUuid)] | .[0] // null) else null end) as $vg |
              (if $pv != null then ([($l.lvm // [])[]? | select(.pvPartitionNumber == $p.number)] | .[0] // null) else null end) as $lvmItem |
              if ($pv != null and $vg != null and $lvmItem != null) then
                (if $lvmItem.freeSpacePolicy == "preserveOriginal" then $vg.originalFreeBytes else 0 end) as $reservedFree |
                ($pv.peStartBytes + $reservedFree + lv_min_sum($vg; $lvmItem)) as $pvReq |
                ([($p.originalSectors * $logical), $pv.originalBytes, $pv.minBytes, $pvReq] | max) as $minB |
                align_up((($minB / $logical) | ceil); $alignment)
              else align_up($p.originalSectors; $alignment) end
            else align_up($p.originalSectors; $alignment) end;
          def item_min_sectors($it):
            if $it.mode == "original" then $it.p.originalSectors
            elif $it.mode == "fixed" then align_up((($it.o.fixedBytes // 0) / $logical | ceil); $alignment)
            else lvm_pv_min_sectors($it.p) end;
          (all($items[]; .mode == "original") and all(($l.lvm // [])[]; (.freeSpacePolicy // "preserveOriginal") == "preserveOriginal" and all((.volumes // [])[]; (.mode // "original") == "original"))) as $allOriginal |
          (any($items[]; .mode == "fixed" and ((.o.fixedBytes // 0) > (.p.originalSectors * $logical))) or
           (if ($s.version == 2 and $s.lvm != null) then
              any(($s.lvm.vgs // [])[]; . as $vg |
                ([($l.lvm // [])[]? | select(.pvPartitionNumber == $vg.pvPartitionNumbers[0])] | .[0] // null) as $item |
                if $item == null then false else
                  any($vg.lvs[]; . as $lv |
                    ([$item.volumes[]? | select(.uuid == $lv.uuid)] | .[0] // null) as $lvPlan |
                    ($lvPlan != null and $lvPlan.mode == "fixed" and (($lvPlan.fixedBytes // 0) > $lv.originalBytes)))
                end)
            else false end)) as $hasFixedGreater |
          (($allOriginal|not) and ($hasFixedGreater|not)) as $canFallback |
          ($sp | map(.startSectors + .originalSectors) | max) as $origMaxEnd |
          ($origMaxEnd + $backup) as $rOrigSectors |
          ($rOrigSectors * $logical) as $rOrigBytes |
          (if $mbrExtended then ([$sp[] | select(.kind == "extended")][0]) else null end) as $extended |
          (if $mbrExtended then ([$items[] | select(.p.kind == "logical")] | sort_by([.p.startSectors, .p.number])) else [] end) as $logicalItems |
          (if $mbrExtended then $logicalItems[-1].p.number else null end) as $lastLogicalNumber |
          def pack_with_sizes($sizes):
            ([range(0;($items|length)) as $i | if $items[$i].p.kind == "logical" then $sizes[$i] else empty end] | add // 0) as $logicalPayloadSectors |
            (if $mbrExtended then (($logicalItems|length) * $extended.ebrReservedSectors + $logicalPayloadSectors) else 0 end) as $logicalFootprint |
            (if $mbrExtended and $extended.minSectors > $logicalFootprint then $extended.minSectors - $logicalFootprint else 0 end) as $extendedTailSectors |
            reduce range(0;($items|length)) as $i ({cursor:$front, logicalStart:null, logicalEnd:null, out:[]};
              ($items[$i]) as $item | ($sizes[$i]) as $size |
              if $size < $item.p.originalSectors then error("original size violated") else . end |
              .cursor = align_up(.cursor;$alignment) |
              if $mbrExtended and $item.p.kind == "logical" then .cursor = align_up(.cursor + $extended.ebrReservedSectors;$alignment) else . end |
              (if $mbrExtended and $item.p.kind == "logical" then
                (if .logicalStart == null or .cursor < .logicalStart then .cursor else .logicalStart end)
               else .logicalStart end) as $lStart |
              (if $mbrExtended and $item.p.kind == "logical" then
                (if .logicalEnd == null or (.cursor + $size) > .logicalEnd then (.cursor + $size) else .logicalEnd end)
               else .logicalEnd end) as $lEnd |
              .logicalStart = $lStart |
              .logicalEnd = $lEnd |
              .out += [$item.p + {startSectors:.cursor,resolvedSectors:$size}] |
              .cursor += $size |
              if $mbrExtended and $item.p.kind == "logical" and $item.p.number == $lastLogicalNumber then .cursor += $extendedTailSectors else . end) |
            (if $mbrExtended then
              (.logicalStart - $extended.ebrReservedSectors) as $extStart |
              (if .logicalEnd > ($extStart + $extended.minSectors) then .logicalEnd else ($extStart + $extended.minSectors) end) as $extEnd |
              {cursor: .cursor, extendedStart: $extStart, extendedEnd: $extEnd, maxEnd: ([.cursor, $extEnd] | max), out: .out}
             else {cursor: .cursor, maxEnd: .cursor, out: .out} end);
          ([$items[] | item_min_sectors(.)]) as $minSizes |
          (if $allOriginal then $rOrigSectors else (pack_with_sizes($minSizes).maxEnd + $back) end) as $rAdjSectors |
          ($rAdjSectors * $logical) as $rAdjBytes |
          (if $allOriginal then "original"
           elif ($canFallback and $rOrigSectors < $rAdjSectors) then "original_fallback"
           else "layout" end) as $staticBasis |
          (if $staticBasis == "original" or $staticBasis == "original_fallback" then $rOrigBytes else $rAdjBytes end) as $minTargetBytes |
          if any($sp[]; .startSectors < 0 or .originalSectors <= 0) then error("source geometry invalid")
          elif $allOriginal then
            if $rOrigSectors > $target then
              {ok:false, reason:"TARGET_DISK_TOO_SMALL", required:$rOrigBytes, target:($target * $logical), basis:"original", originalLayoutBytes:$rOrigBytes, layoutBytes:$rOrigBytes, minTargetBytes:$rOrigBytes}
            else
              ($sp | map(. + {resolvedSectors:.originalSectors})) as $resolved |
              if any($resolved[]; .startSectors < $firstLBA) then error("layout precedes gpt first usable lba")
              else {ok:true, basis:"original", originalLayoutBytes:$rOrigBytes, layoutBytes:$rOrigBytes, minTargetBytes:$rOrigBytes, partitions:$resolved} end
            end
          elif $rAdjSectors <= $target then
            ($items | map(if .mode == "original" then .p.originalSectors elif .mode == "fixed" then align_up(((.o.fixedBytes // 0) / $logical|ceil);$alignment) else 0 end)) as $pre |
            ($pre|add) as $used |
            (if $remainingCount == 1 then align_down(($available-$used);$alignment) else 0 end) as $remaining |
            def remaining_that_fits($low; $high):
              if $low >= $high then $low
              else (($low + $high + 1) / 2 | floor) as $middle |
                ([$items[] | if .mode == "remaining" then ($middle * $alignment) elif .mode == "fixed" then align_up(((.o.fixedBytes // 0) / $logical|ceil);$alignment) else .p.originalSectors end]) as $candSizes |
                if (pack_with_sizes($candSizes).maxEnd <= ($target - $back))
                then remaining_that_fits($middle; $high)
                else remaining_that_fits($low; $middle - 1)
                end
              end;
            (if $remainingCount == 1 then
               ([range(0;($items|length)) as $i | select($items[$i].mode == "remaining") | $minSizes[$i]] | first) as $minimumRemaining |
               if $remaining < $minimumRemaining then $remaining else (remaining_that_fits($minimumRemaining / $alignment; $remaining / $alignment) * $alignment) end
             else 0 end) as $resolvedRemaining |
            ([$items[] | if .mode == "remaining" then $resolvedRemaining elif .mode == "fixed" then align_up(((.o.fixedBytes // 0) / $logical|ceil);$alignment) else .p.originalSectors end]) as $finalSizes |
            (pack_with_sizes($finalSizes)) as $packed |
            if $packed.maxEnd > ($target - $back) then error("layout exceeds target") else . end |
            ($packed.out) as $leaves |
            (if $mbrExtended then
               ($leaves + [$extended + {startSectors:$packed.extendedStart,resolvedSectors:($packed.extendedEnd - $packed.extendedStart)}] | sort_by(.number))
             else $leaves end) as $resolved |
            if any($resolved[]; .startSectors < $firstLBA) then error("layout precedes gpt first usable lba")
            else {ok:true, basis:"layout", originalLayoutBytes:$rOrigBytes, layoutBytes:$rAdjBytes, minTargetBytes:$minTargetBytes, partitions:$resolved} end
          elif ($canFallback and $rOrigSectors <= $target) then
            ($sp | map(. + {resolvedSectors:.originalSectors})) as $resolved |
            if any($resolved[]; .startSectors < $firstLBA) then error("layout precedes gpt first usable lba")
            else {ok:true, basis:"original_fallback", originalLayoutBytes:$rOrigBytes, layoutBytes:$rAdjBytes, minTargetBytes:$minTargetBytes, partitions:$resolved} end
          else
            {ok:false, reason:"TARGET_DISK_TOO_SMALL", required:$minTargetBytes, target:($target * $logical), basis:$staticBasis, originalLayoutBytes:$rOrigBytes, layoutBytes:$rAdjBytes, minTargetBytes:$minTargetBytes}
          end' >"$plan_json_file" || { rm -f -- "$plan_json_file" "$rootpxe_resolved_layout_file"; unset rootpxe_resolved_layout_file; return 1; }
    plan_ok=$(jq -r '.ok' "$plan_json_file" 2>/dev/null) || { rm -f -- "$plan_json_file" "$rootpxe_resolved_layout_file"; unset rootpxe_resolved_layout_file; return 1; }
    if [[ $plan_ok != true && $plan_ok != false ]]; then
        rm -f -- "$plan_json_file" "$rootpxe_resolved_layout_file"
        unset rootpxe_resolved_layout_file
        return 1
    fi
    if [[ $plan_ok != true ]]; then
        plan_reason=$(jq -er '.reason // empty' "$plan_json_file" 2>/dev/null || true)
        if [[ $plan_reason == TARGET_DISK_TOO_SMALL ]]; then
            plan_req=$(jq -er '.required // empty' "$plan_json_file" 2>/dev/null || true)
            plan_tgt=$(jq -er '.target // empty' "$plan_json_file" 2>/dev/null || true)
            plan_fail_basis=$(jq -er '.basis // empty' "$plan_json_file" 2>/dev/null || true)
            rootpxe_layout_validation_code=INVALID_DEPLOYMENT_LAYOUT
            rootpxe_layout_validation_reason=TARGET_DISK_TOO_SMALL
            if [[ $plan_req =~ ^[1-9][0-9]*$ && $plan_tgt =~ ^[1-9][0-9]*$ && -n $plan_fail_basis ]]; then
                rootpxe_layout_validation_extra="required=$plan_req target=$plan_tgt basis=$plan_fail_basis"
            fi
        fi
        rm -f -- "$plan_json_file" "$rootpxe_resolved_layout_file"
        unset rootpxe_resolved_layout_file
        return 1
    fi
    jq -e '.partitions' "$plan_json_file" >"$rootpxe_resolved_layout_file" || { rm -f -- "$plan_json_file" "$rootpxe_resolved_layout_file"; unset rootpxe_resolved_layout_file; return 1; }
    rootpxe_resolved_layout_basis=$(jq -er '.basis' "$plan_json_file" 2>/dev/null) || { rm -f -- "$plan_json_file" "$rootpxe_resolved_layout_file"; unset rootpxe_resolved_layout_file; return 1; }
    rootpxe_resolved_layout_min_target_bytes=$(jq -er '.minTargetBytes' "$plan_json_file" 2>/dev/null) || { rm -f -- "$plan_json_file" "$rootpxe_resolved_layout_file"; unset rootpxe_resolved_layout_file; return 1; }
    rm -f -- "$plan_json_file"
    export rootpxe_resolved_layout_file rootpxe_resolved_layout_basis rootpxe_resolved_layout_min_target_bytes
    rootpxe_validate_lvm_deployment_layout "$schema_file" "$layout_file" "$rootpxe_resolved_layout_file" || return 1
    # A layout that preserves every captured partition — including an automatic
    # original-geometry fallback — must keep d1.partitions as its only
    # partition-table source; the resolved JSON stays private runtime metadata.
    if [[ $rootpxe_resolved_layout_basis == original || $rootpxe_resolved_layout_basis == original_fallback ]] || jq -e '((.partitions // []) | all(.mode == "original" or .mode == "derived")) and ((.lvm // []) | all((.freeSpacePolicy // "preserveOriginal") == "preserveOriginal" and ((.volumes // []) | all(.mode == "original"))))' "$layout_file" >/dev/null 2>&1; then
        rootpxe_deployment_layout_changed=no
    else
        rootpxe_deployment_layout_changed=yes
    fi
    export rootpxe_deployment_layout_changed
    if [[ $rootpxe_resolved_layout_basis == original_fallback ]]; then
        if declare -F rootpxe_console_message >/dev/null 2>&1; then
            rootpxe_console_message INFO 'Target disk fits original layout only; remaining keeps original size'
        fi
        if declare -F rootpxe_task_log_append >/dev/null 2>&1; then
            rootpxe_task_log_append 'INFO: 目标磁盘仅能容纳原始布局，剩余空间分区保持原始大小'
        fi
        if declare -F rootpxe_stage >/dev/null 2>&1 && [[ -n ${taskid:-} && -n ${task_token:-} && -n ${pxeapi:-} ]]; then
            rootpxe_stage layout_validation 'target disk fits original layout only; keeping remaining size'
        fi
    fi
}

# Resolve only the LVM extension after the physical partition layout has been
# resolved.  The result is a root-only plan; it intentionally contains no
# command text and is safe to validate before a disk permit is requested.
rootpxe_validate_lvm_deployment_layout_single() {
    local schema_file="$1" layout_file="$2" partition_plan="$3"
    rm -f -- "${rootpxe_resolved_lvm_layout_file:-}"; unset rootpxe_resolved_lvm_layout_file
    command -v jq >/dev/null 2>&1 || return 1
    jq -e 'if has("lvm") then (.version == 2 and .lvm.version == 1 and .lvm.captureMode == "per_lv" and .lvm.resizePolicy == "grow_only") else true end' "$schema_file" >/dev/null 2>&1 || return 1
    if ! jq -e 'has("lvm")' "$schema_file" >/dev/null 2>&1; then
        jq -e '([.partitions[] | select(.fs == "LVM2_member" or .role == "lvm_pv" or ((.typeGuid // "") | ascii_downcase | IN("8e","0x8e","e6d6d379-f507-44c2-a23c-238f2a3df928")))] | length) == 0' "$schema_file" >/dev/null 2>&1 || return 1
        jq -e '((.lvm // [])|length) == 0' "$layout_file" >/dev/null 2>&1
        return
    fi
    rootpxe_resolved_lvm_layout_file=$(mktemp /tmp/rootpxe-resolved-lvm.XXXXXX) || return 1
    chmod 600 "$rootpxe_resolved_lvm_layout_file" && rootpxe_register_derived_layout_file "$rootpxe_resolved_lvm_layout_file" || { rm -f -- "$rootpxe_resolved_lvm_layout_file"; unset rootpxe_resolved_lvm_layout_file; return 1; }
    rootpxe_lvm_json_jq -n --arg basis "${rootpxe_resolved_layout_basis:-}" --slurpfile schema "$schema_file" --slurpfile layout "$layout_file" --slurpfile partitions "$partition_plan" '
      def bynum($n): (.[] | select(.number == $n));
      def safe_nonnegative: type == "number" and floor == . and . >= 0 and . <= 9007199254740991;
      def modebytes($v;$capacity;$extent):
        if $v.mode == "original" then $v.originalBytes
        elif $v.mode == "fixed" then $v.fixedBytes
        else 0 end;
      ($schema[0]) as $s | ($layout[0]) as $l | ($partitions[0]) as $resolved |
      ($s.lvm) as $ls | ($l.lvm // []) as $ll |
      ([$ll[]? | (.volumes // [])[] | select(.mode == "remaining")] | length) as $globalRemaining |
      if ($ls.version != 1 or $ls.captureMode != "per_lv" or $ls.resizePolicy != "grow_only" or ($ls.pvs|length)!=1 or ($ls.vgs|length)!=1 or ($ll|length)!=1) then error("invalid lvm topology") else . end |
      if $globalRemaining > 1 then error("multiple remaining lvm volumes") else . end |
      ($ls.pvs[0]) as $pv | ($ls.vgs[0]) as $vg | ($ll[0]) as $plan |
      ($l.partitions // $l) as $physicalLayout |
      ([$physicalLayout[] | select(.number == $pv.partitionNumber)] | if length == 1 then .[0] else error("lvm pv layout missing") end) as $pvPlan |
      ($pvPlan.mode // "original") as $pvMode |
      if ($pvMode|IN("original","fixed","remaining")|not) or ($pvMode == "original" and ([$plan.volumes[] | select((.mode // "original") != "original")] | length) != 0) then error("lvm pv and lv mode mismatch") else . end |
      if ([$plan.volumes[] | select(has("percentage"))] | length) != 0 then error("percentage mode is retired") else . end |
      if ($pv.vgUuid != $vg.uuid or $pv.partitionNumber != $vg.pvPartitionNumbers[0] or $plan.pvPartitionNumber != $pv.partitionNumber or ($plan.freeSpacePolicy|IN("preserveOriginal","allocateToRemaining")|not) or ($plan.volumes|length) != ($vg.lvs|length)) then error("lvm identity mismatch") else . end |
      ((($s.partitions // []) | map(select(.number == $pv.partitionNumber))) | if length == 1 then .[0] else null end) as $sourcePV |
      ([$resolved[] | select(.number == $pv.partitionNumber)]|if length==1 then .[0] else error("resolved pv missing") end) as $resolvedPV |
      if (($s.logicalSectorBytes|safe_nonnegative|not) or $s.logicalSectorBytes == 0 or ($resolvedPV.resolvedSectors|safe_nonnegative|not) or $resolvedPV.resolvedSectors > (9007199254740991 / $s.logicalSectorBytes | floor)) then error("unsafe pv capacity") else . end |
      ($resolvedPV.resolvedSectors * $s.logicalSectorBytes) as $pvBytes |
      if ($pvBytes < $pv.originalBytes or $pvBytes < $pv.minBytes or $pv.peStartBytes < 0 or $pv.peStartBytes >= $pvBytes) then error("invalid pv capacity") else . end |
      (((($pvBytes - $pv.peStartBytes - (if $plan.freeSpacePolicy == "preserveOriginal" then $vg.originalFreeBytes else 0 end)) / $vg.extentBytes)|floor) * $vg.extentBytes) as $capacity |
      if $capacity < 0 then error("pv capacity exhausted") else . end |
      [$vg.lvs[] as $lv |
        ([$plan.volumes[] | select(.uuid == $lv.uuid)]) as $matches |
        (if ($matches|length) != 1 then error("lvm volume identity") else $matches[0] end) as $v |
        if (($v.mode|IN("original","fixed","remaining")|not)) then error("lvm volume identity") else . end |
        # Swap has no payload and is recreated after a possible lvextend.  It
        # remains resizable=false in capture metadata, so accept non-original
        # modes only for the exact typed swap schema contract.
        if ($lv.fs == "swap" and ($lv.role != "swap" or $lv.resizable != false or (($lv.artifact // "") != "") or (($lv.swapUuid|type) != "string") or ($lv.swapUuid|length) == 0)) then error("invalid recreated swap volume") else . end |
        if ((($lv.resizable != true) or ($lv.role == "swap")) and (($lv.fs != "swap") or ($lv.role != "swap") or ($lv.resizable != false) or (($lv.artifact // "") != "") or (($lv.swapUuid|type) != "string") or (($lv.swapUuid|length) == 0)) and $v.mode != "original") then error("protected lvm volume") else . end |
        if $v.mode == "fixed" and (($v.fixedBytes|type)!="number" or $v.fixedBytes < $lv.minBytes or ($v.fixedBytes % $vg.extentBytes)!=0) then error("invalid fixed lvm volume") else . end |
        if ($v.mode == "original" or $v.mode == "remaining") and ($v|has("fixedBytes")) then error("unexpected lvm fields") else . end |
        {schema:$lv,layout:$v}] as $items |
      if ([$items[].layout|select(.mode=="remaining")]|length)>1 then error("multiple remaining lvm volumes") else . end |
      if $pvMode == "fixed" then
        if $sourcePV == null or $plan.freeSpacePolicy != "preserveOriginal" or ([$items[].layout|select(.mode=="remaining")]|length) != 0 or ([$items[].layout|select(.mode=="fixed")]|length) == 0 then error("fixed pv is not derived from fixed lvs")
        else
          if (([$sourcePV.originalSectors, $pv.originalBytes, $pv.minBytes, $pv.peStartBytes, $vg.originalFreeBytes, $vg.extentBytes] | all(safe_nonnegative) | not) or $sourcePV.originalSectors > (9007199254740991 / $s.logicalSectorBytes | floor) or ([$items[] | if .layout.mode == "fixed" then .layout.fixedBytes else .schema.originalBytes end] | all(safe_nonnegative) | not)) then error("unsafe fixed pv capacity")
          else
          ([$items[] | if .layout.mode == "fixed" then .layout.fixedBytes else .schema.originalBytes end] | add) as $lvBytes |
          ($pv.peStartBytes + $vg.originalFreeBytes) as $metadataBytes |
          ($metadataBytes + $lvBytes) as $lvRequiredBytes |
          ([$sourcePV.originalSectors * $s.logicalSectorBytes, $pv.originalBytes, $pv.minBytes, $lvRequiredBytes] | max) as $rawPVBytes |
          ((262144 / $s.logicalSectorBytes | floor | if . < 1 then 1 else . end) * $s.logicalSectorBytes) as $pvAlignmentBytes |
          (($rawPVBytes / $pvAlignmentBytes | ceil) * $pvAlignmentBytes) as $derivedPVBytes |
          if $lvBytes > 9007199254740991 or $metadataBytes > 9007199254740991 or $lvRequiredBytes > 9007199254740991 or $rawPVBytes > 9007199254740991 or $derivedPVBytes > 9007199254740991 or ($pvPlan|has("fixedBytes")|not) or $pvPlan.fixedBytes != $derivedPVBytes or $pvBytes != $derivedPVBytes then error("fixed pv capacity mismatch") else . end
          end
        end
      else . end |
      ($items | map(. + {bytes:modebytes((.schema + .layout);$capacity;$vg.extentBytes)})) as $pre |
      ($pre|map(.bytes)|add) as $used |
      if $basis == "original_fallback" then
        ([ $items[] | .schema.originalBytes ] | add) as $origLVBytes |
        if $pvBytes != $pv.originalBytes or $origLVBytes > ($pvBytes - $pv.peStartBytes - $vg.originalFreeBytes) then error("lvm original fallback exceeded")
        else
          ($items | map(.schema + {resolvedBytes:.schema.originalBytes})) as $volumes |
          {pv:$pv,vg:$vg,pvBytes:$pvBytes,freeSpacePolicy:"preserveOriginal",basis:"original_fallback",volumes:$volumes}
        end
      else
        if $used > $capacity then error("lvm capacity exceeded") else . end |
        (reduce $pre[] as $item ({out:[]};
          ($item.schema + {resolvedBytes:(if $item.layout.mode == "remaining" then ((($capacity-$used)/$vg.extentBytes|floor)*$vg.extentBytes) else $item.bytes end)}) as $entry |
          if $entry.resolvedBytes < $entry.minBytes then error("lvm minimum") else .out += [$entry] end
         ) | .out) as $volumes |
        if ([$volumes[]|.resolvedBytes]|add) > $capacity then error("lvm resolved capacity") else {pv:$pv,vg:$vg,pvBytes:$pvBytes,freeSpacePolicy:$plan.freeSpacePolicy,volumes:$volumes} end
      end' >"$rootpxe_resolved_lvm_layout_file" || { rm -f "$rootpxe_resolved_lvm_layout_file"; unset rootpxe_resolved_lvm_layout_file; return 1; }
    export rootpxe_resolved_lvm_layout_file
}

# Restore metadata and per-LV payloads only after a matching deploy permit.
# The PV never has a raw payload: doing so would overwrite the layout just
# resolved from the immutable task snapshot.
rootpxe_restore_lvm_volumes_single() {
    local rootpxe_restore_status_file rootpxe_restore_status_rc plan="${rootpxe_resolved_lvm_layout_file:-}"
    rootpxe_restore_lvm_error_code=LVM_RESTORE_PREFLIGHT_FAILED
    rootpxe_restore_lvm_error_reason=preflight_or_validation
    rootpxe_restore_status_file=$(mktemp /tmp/rootpxe-lvm-restore-status.XXXXXX) || return 1
    # Keep a caller-visible default even when a preflight branch fails before
    # it can name a narrower cause inside the isolated restore subshell.
    printf '%s|%s\n' "$rootpxe_restore_lvm_error_code" "$rootpxe_restore_lvm_error_reason" >"$rootpxe_restore_status_file" || { rm -f -- "$rootpxe_restore_status_file"; return 1; }
    (
    rootpxe_restore_lvm_fail() {
        printf '%s|%s\n' "$1" "$2" >"$rootpxe_restore_status_file"
        return 1
    }
    local image_path="$1" target_disk="$2" plan="${rootpxe_resolved_lvm_layout_file:-}" pv vg pv_part pv_path parent_progress_key pv_meta vg_cfg lv_name lv_uuid lv_fs lv_artifact lv_bytes swap_uuid target_id actual_size current_size pv_original pv_bytes vg_uuid extent lv_list expected_lvs prevalidated_lvs=0 restored_lvs=0 xfs_mount="" vg_active=no vgs_json pvs_json lvs_json vgs_diag pvs_diag
    local -A seen_lv_names=() seen_artifacts=()
    rootpxe_restore_lvm_cleanup_exit() {
        local primary_rc=$? cleanup_reason='' vg_can_deactivate=yes mount_state mount_query_rc=0
        trap - EXIT
        if [[ -n $xfs_mount ]]; then
            if mount_state=$(findmnt -rn --mountpoint "$xfs_mount" -o TARGET 2>/dev/null); then
                if [[ $mount_state != "$xfs_mount" ]]; then
                    vg_can_deactivate=no; cleanup_reason=xfs_mount_state_unavailable
                elif ! umount "$xfs_mount" >/dev/null 2>&1; then
                    vg_can_deactivate=no; cleanup_reason=xfs_unmount_failed
                fi
            else
                mount_query_rc=$?
                if [[ $mount_query_rc -ne 1 || -n $mount_state ]]; then vg_can_deactivate=no; cleanup_reason=xfs_mount_state_unavailable; fi
            fi
            if [[ $vg_can_deactivate == yes ]]; then rmdir "$xfs_mount" >/dev/null 2>&1 || cleanup_reason=xfs_directory_cleanup_failed; fi
        fi
        if [[ $vg_active == yes && $vg_can_deactivate == yes && -n ${vg:-} && -n ${vg_uuid:-} ]]; then
            rootpxe_lvm_native vgchange -an --select "vg_uuid=$vg_uuid" "$vg" >/dev/null 2>&1 || cleanup_reason=vg_deactivation_failed
        fi
        if [[ -n ${lv_list:-} ]]; then
            rm -f -- "$lv_list" || { [[ -n $cleanup_reason ]] || cleanup_reason=temporary_file_cleanup_failed; }
        fi
        if [[ -n $cleanup_reason ]]; then
            printf 'PXEOS_STAGE=lvm_restore CODE=LVM_RESTORE_CLEANUP_FAILED REASON=%s\n' "$cleanup_reason" >&2
            if [[ $primary_rc -eq 0 ]]; then
                printf '%s|%s\n' LVM_RESTORE_CLEANUP_FAILED "$cleanup_reason" >"$rootpxe_restore_status_file"
                primary_rc=1
            fi
        fi
        exit "$primary_rc"
    }
    trap rootpxe_restore_lvm_cleanup_exit EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    trap 'exit 129' HUP
    [[ ${rootpxe_disk_permit_granted:-no} == yes && -r $plan ]] || { rootpxe_restore_lvm_fail LVM_RESTORE_PERMIT_FAILED permit_or_plan; return 1; }
    target_id=$(rootpxe_disk_stable_identity "$target_disk") || { rootpxe_restore_lvm_fail LVM_RESTORE_TARGET_IDENTITY_FAILED stable_identity; return 1; }
    [[ ${rootpxe_disk_permit_target_id:-} == "$target_id" && ${rootpxe_disk_permit_operation:-} =~ ^(deploy_write|nvme_format\+deploy_write)$ ]] || { rootpxe_restore_lvm_fail LVM_RESTORE_PERMIT_FAILED target_or_operation; return 1; }
    pv=$(jq -er '.pv.uuid' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED pv_uuid; return 1; }; vg=$(jq -er '.vg.name' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED vg_name; return 1; }
    pv_original=$(jq -er '.pv.originalBytes' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED pv_original_bytes; return 1; }; vg_uuid=$(jq -er '.vg.uuid' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED vg_uuid; return 1; }; extent=$(jq -er '.vg.extentBytes' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED vg_extent_bytes; return 1; }
    pv_part=$(jq -er '.pv.partitionNumber' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED pv_partition; return 1; }
    pv_path=$(rootpxe_lvm_partition_path "$target_disk" "$pv_part") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED pv_partition; return 1; }
    parent_progress_key="d1:p${pv_part}"
    rootpxe_partition_progress_item "$parent_progress_key" preparing - "准备重建 LVM 物理卷"
    pv_meta=$(jq -er '.pv.artifact' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED pv_artifact; return 1; }; vg_cfg=$(jq -er '.pv.vgConfigArtifact' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED vg_config_artifact; return 1; }
    rootpxe_lvm_safe_identifier "$pv" && rootpxe_lvm_validate_vg_name "$vg" && rootpxe_lvm_safe_identifier "$vg_uuid" || { rootpxe_restore_lvm_fail LVM_RESTORE_IDENTIFIER_INVALID pv_or_vg; return 1; }
    rootpxe_safe_relative_path "$pv_meta" >/dev/null && rootpxe_safe_relative_path "$vg_cfg" >/dev/null || { rootpxe_restore_lvm_fail LVM_RESTORE_ARTIFACT_PATH_INVALID pv_or_vg_config; return 1; }
    [[ -r "$image_path/$pv_meta" && -r "$image_path/$vg_cfg" ]] || { rootpxe_restore_lvm_fail LVM_RESTORE_METADATA_ARTIFACT_MISSING pv_or_vg_config; return 1; }
    # The PV sidecar is not a decorative artifact: it binds the restore file
    # to the captured PV UUID before any destructive LVM command is issued.
    rootpxe_lvm_pv_sidecar_binds_uuid "$image_path/$pv_meta" "$pv" || { rootpxe_restore_lvm_fail LVM_RESTORE_PV_METADATA_MISMATCH pv_uuid; return 1; }
    [[ $pv_original =~ ^[1-9][0-9]*$ && $extent =~ ^[1-9][0-9]*$ ]] || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_SIZE_INVALID pv_or_extent; return 1; }
    # Process substitution would hide jq's exit status from the while loop.
    # Materialise and validate the whole NUL-framed LV list before *any* LVM
    # metadata command: malformed/empty plans must fail loud without writes.
    lv_list=$(mktemp /tmp/rootpxe-lvm-restore.XXXXXX) || { rootpxe_restore_lvm_fail LVM_LV_LIST_CREATE_FAILED mktemp; return 1; }
    chmod 600 "$lv_list" || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_LIST_CREATE_FAILED chmod; return 1; }
    if ! jq -jr '.volumes[]|.name,"\u0000",.uuid,"\u0000",.fs,"\u0000",(.artifact // ""),"\u0000",(.resolvedBytes|tostring),"\u0000",(.swapUuid // ""),"\u0000"' "$plan" >"$lv_list"; then
        rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_LIST_BUILD_FAILED jq; return 1
    fi
    expected_lvs=$(jq -er '.volumes|length' "$plan") || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_LIST_COUNT_FAILED jq; return 1; }
    [[ $expected_lvs =~ ^[1-9][0-9]*$ ]] || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_LIST_COUNT_FAILED invalid; return 1; }
    rootpxe_lvm_json_jq -e '
      (.volumes) as $volumes |
      ($volumes|type=="array" and length > 0 and
       all($volumes[]; (.name|type=="string" and test("^[A-Za-z0-9._+-]{1,160}$")) and
                         (.uuid|type=="string" and test("^[A-Za-z0-9._:+-]{1,160}$")) and
                         (.fs|IN("ext2","ext3","ext4","xfs","swap")) and
                         (.resolvedBytes|type=="number" and . > 0)) and
       ([$volumes[].name]|unique|length) == ($volumes|length))
    ' "$plan" >/dev/null || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_PLAN_INVALID schema; return 1; }
    # Validate every payload contract before metadata writes.  Artifact names
    # are deliberately restricted to one Windows-safe filename: schema paths
    # are never interpreted as directories and are not scanned for fallbacks.
    [[ -s $lv_list ]] || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_LIST_EMPTY_FAILED empty; return 1; }
    while IFS= read -r -d '' lv_name && IFS= read -r -d '' lv_uuid && IFS= read -r -d '' lv_fs && IFS= read -r -d '' lv_artifact && IFS= read -r -d '' lv_bytes && IFS= read -r -d '' swap_uuid; do
        rootpxe_lvm_validate_mapper_name "$vg" "$lv_name" && rootpxe_lvm_safe_identifier "$lv_uuid" && [[ $lv_bytes =~ ^[1-9][0-9]*$ ]] || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_PLAN_INVALID "lv_${lv_name}_identity_or_size"; return 1; }
        [[ ${seen_lv_names[$lv_name]:-0} -eq 0 ]] || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_PLAN_INVALID "lv_${lv_name}_duplicate"; return 1; }
        seen_lv_names[$lv_name]=1
        case $lv_fs in ext2|ext3|ext4|xfs)
            [[ -n $lv_artifact ]] && rootpxe_lvm_storage_filename "$lv_artifact" && rootpxe_safe_relative_path "$lv_artifact" >/dev/null && [[ -r "$image_path/$lv_artifact" && ${seen_artifacts[${lv_artifact,,}]:-0} -eq 0 ]] || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_ARTIFACT_INVALID_OR_MISSING "lv_${lv_name}"; return 1; }
            seen_artifacts[${lv_artifact,,}]=1
            [[ -z $swap_uuid ]] || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_PLAN_INVALID "lv_${lv_name}_swap_uuid"; return 1; }
            ;;
        swap)
            [[ -z $lv_artifact ]] && rootpxe_lvm_safe_identifier "$swap_uuid" || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_PLAN_INVALID "lv_${lv_name}_swap_artifact_or_uuid"; return 1; }
            ;;
        *) rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_PLAN_INVALID "lv_${lv_name}_filesystem"; return 1;;
        esac
        prevalidated_lvs=$((prevalidated_lvs + 1))
    done <"$lv_list"
    [[ $prevalidated_lvs -eq $expected_lvs ]] || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_LIST_COUNT_FAILED parsed; return 1; }
    pv_bytes=$(jq -er '.pvBytes' "$plan") || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_FIELD_FAILED pv_bytes; return 1; }
    [[ $pv_bytes =~ ^[1-9][0-9]*$ && $pv_bytes -ge $pv_original ]] || { rootpxe_restore_lvm_fail LVM_RESTORE_PLAN_SIZE_INVALID pv_bytes; return 1; }
    # A host VG with the requested name but a different UUID is never a
    # restoration candidate.  Detect it before pvcreate/vgcfgrestore so an
    # unrelated local VG cannot be selected by name during metadata import.
    # Do not pass the requested VG name to vgs: a clean target has no VG yet
    # and some LVM versions return non-zero for that lookup.  A successful
    # complete report with no matching row is the expected empty-disk case.
    vgs_diag=$(mktemp /tmp/rootpxe-lvm-vgs-query.XXXXXX) || { rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_QUERY_FAILED vgs_diag_create; return 1; }
    chmod 600 "$vgs_diag" || { rm -f -- "$vgs_diag"; rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_QUERY_FAILED vgs_diag_permissions; return 1; }
    vgs_json=$(LC_ALL=C rootpxe_lvm_native vgs --reportformat json -o vg_name,vg_uuid 2>"$vgs_diag") || { rm -f -- "$vgs_diag"; rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_QUERY_FAILED vgs; return 1; }
    [[ ! -s $vgs_diag ]] || { rm -f -- "$vgs_diag"; rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_QUERY_FAILED vgs_diagnostic; return 1; }
    rm -f -- "$vgs_diag"
    rootpxe_lvm_json_jq -e --arg name "$vg" --arg uuid "$vg_uuid" '
      (.report|type == "array" and length == 1 and ((.[0].vg? // [])|type == "array") and
       ((.[0].vg // []) | map(select(.vg_name == $name or .vg_uuid == $uuid)) |
        all(.[]; (.vg_name == $name and .vg_uuid == $uuid))))
    ' <<<"$vgs_json" >/dev/null || { rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_CONFLICT name_or_uuid; return 1; }
    # If an active host VG already presents this identity, its only PV must be
    # the permitted target partition.  Matching VG/PV UUIDs on a source disk
    # are otherwise indistinguishable to vgcfgrestore and must fail closed.
    pvs_diag=$(mktemp /tmp/rootpxe-lvm-pvs-query.XXXXXX) || { rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_QUERY_FAILED pvs_diag_create; return 1; }
    chmod 600 "$pvs_diag" || { rm -f -- "$pvs_diag"; rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_QUERY_FAILED pvs_diag_permissions; return 1; }
    pvs_json=$(LC_ALL=C rootpxe_lvm_native pvs --reportformat json -o pv_name,pv_uuid,vg_name,vg_uuid 2>"$pvs_diag") || { rm -f -- "$pvs_diag"; rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_QUERY_FAILED pvs; return 1; }
    [[ ! -s $pvs_diag ]] || { rm -f -- "$pvs_diag"; rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_QUERY_FAILED pvs_diagnostic; return 1; }
    rm -f -- "$pvs_diag"
    rootpxe_lvm_json_jq -e --arg path "$pv_path" --arg pv "$pv" --arg vg "$vg" --arg vguuid "$vg_uuid" '
      (.report|type == "array" and length == 1 and ((.[0].pv? // [])|type == "array") and
       ((.[0].pv // []) | map(select(.pv_uuid == $pv or .vg_name == $vg or .vg_uuid == $vguuid)) |
        (length == 0 or (length == 1 and .[0].pv_name == $path and .[0].pv_uuid == $pv and .[0].vg_name == $vg and .[0].vg_uuid == $vguuid))))
    ' <<<"$pvs_json" >/dev/null || { rootpxe_restore_lvm_fail LVM_RESTORE_EXISTING_VG_CONFLICT existing_pv_not_target; return 1; }
    # The multi-group dispatcher invokes this exact validation path for every
    # group before it permits the first metadata write.  Keep the branch here,
    # immediately before pvcreate, so a future field added above cannot bypass
    # the all-group no-write barrier.
    [[ ${rootpxe_lvm_restore_preflight_only:-no} == yes ]] && return 0
    rootpxe_console_message INFO "Restoring volume group: $vg."
    rootpxe_run_logged_mutation pvcreate "$pv_path" pvcreate --uuid "$pv" --restorefile "$image_path/$vg_cfg" -ff -y "$pv_path" || { rootpxe_restore_lvm_fail LVM_PV_CREATE_FAILED pvcreate; return 1; }
    rootpxe_run_logged_mutation vgcfgrestore "$vg" vgcfgrestore -f "$image_path/$vg_cfg" "$vg" || { rootpxe_restore_lvm_fail LVM_VG_CONFIG_RESTORE_FAILED vgcfgrestore; return 1; }
    if [[ $pv_bytes -gt $pv_original ]]; then
        rootpxe_run_logged_mutation pvresize "$pv_path" pvresize --setphysicalvolumesize "${pv_bytes}B" "$pv_path" || { rootpxe_restore_lvm_fail LVM_PV_RESIZE_FAILED pvresize; return 1; }
    fi
    if ! rootpxe_run_logged_mutation vgchange "$vg" vgchange -ay --select "vg_uuid=$vg_uuid" "$vg"; then
        rootpxe_run_logged_mutation vgchange "$vg" vgchange -an --select "vg_uuid=$vg_uuid" "$vg" || true
        rootpxe_restore_lvm_fail LVM_VG_ACTIVATION_FAILED vgchange
        return 1
    fi
    vg_active=yes
    rootpxe_partition_progress_item "$parent_progress_key" running - "正在恢复 LVM 逻辑卷"
    vgs_json=$(rootpxe_lvm_native vgs --reportformat json -o vg_name,vg_uuid "$vg" 2>/dev/null) || return 1
    rootpxe_lvm_json_jq -e --arg name "$vg" --arg uuid "$vg_uuid" '
      (.report | (type == "array" and length == 1)) and
      ((.report[0].vg? // []) | (type == "array" and length == 1)) and
      .report[0].vg[0].vg_name == $name and .report[0].vg[0].vg_uuid == $uuid
    ' <<<"$vgs_json" >/dev/null || return 1
    pvs_json=$(rootpxe_lvm_native pvs --reportformat json -o pv_name,pv_uuid,vg_name,vg_uuid "$pv_path" 2>/dev/null) || return 1
    rootpxe_lvm_json_jq -e --arg path "$pv_path" --arg pv "$pv" --arg vg "$vg" --arg vguuid "$vg_uuid" '
      (.report | (type == "array" and length == 1)) and
      ((.report[0].pv? // []) | (type == "array" and length == 1)) and
      .report[0].pv[0].pv_name == $path and .report[0].pv[0].pv_uuid == $pv and
      .report[0].pv[0].vg_name == $vg and .report[0].pv[0].vg_uuid == $vguuid
    ' <<<"$pvs_json" >/dev/null || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_RESTORE_PV_IDENTITY_FAILED restored_pv; return 1; }
    # The list was fully validated before pvcreate.  Re-read its NUL framing
    # here only to bind each verified schema entry to the restored LV.
    while IFS= read -r -d '' lv_name && IFS= read -r -d '' lv_uuid && IFS= read -r -d '' lv_fs && IFS= read -r -d '' lv_artifact && IFS= read -r -d '' lv_bytes && IFS= read -r -d '' swap_uuid; do
        lvs_json=$(rootpxe_lvm_native lvs --reportformat json -o vg_name,vg_uuid,lv_name,lv_uuid,lv_path --select "vg_uuid=$vg_uuid" "$vg/$lv_name" 2>/dev/null) || { rootpxe_restore_lvm_fail LVM_LV_IDENTITY_QUERY_FAILED "lv_${lv_name}"; return 1; }
        rootpxe_lvm_json_jq -e --arg name "$vg" --arg uuid "$vg_uuid" --arg lv "$lv_name" --arg lvuuid "$lv_uuid" '(.report|type=="array" and length==1 and ((.[0].lv? // [])|type=="array") and ((.[0].lv? // [])|length==1) and .[0].lv[0].vg_name==$name and .[0].lv[0].vg_uuid==$uuid and .[0].lv[0].lv_name==$lv and .[0].lv[0].lv_uuid==$lvuuid and .[0].lv[0].lv_path==("/dev/"+$name+"/"+$lv))' <<<"$lvs_json" >/dev/null || { rootpxe_restore_lvm_fail LVM_LV_IDENTITY_FAILED "lv_${lv_name}"; return 1; }
        current_size=$(blockdev --getsize64 "/dev/$vg/$lv_name" 2>/dev/null) || { rootpxe_restore_lvm_fail LVM_LV_SIZE_READ_FAILED "lv_${lv_name}"; return 1; }
        [[ $current_size =~ ^[1-9][0-9]*$ && $lv_bytes -ge $current_size ]] || { rootpxe_restore_lvm_fail LVM_LV_SIZE_INVALID "lv_${lv_name}"; return 1; }
        if [[ $lv_bytes -gt $current_size ]]; then rootpxe_run_logged_mutation lvextend "/dev/$vg/$lv_name" lvextend -y -L "${lv_bytes}B" "/dev/$vg/$lv_name" || { rootpxe_restore_lvm_fail LVM_LV_EXTEND_FAILED "lv_${lv_name}"; return 1; }; fi
        rootpxe_partition_progress_restore_key="d1:p${pv_part}:lv:${lv_uuid}"
        if [[ $lv_fs == swap ]]; then
            rootpxe_run_logged_mutation mkswap "/dev/$vg/$lv_name" mkswap -U "$swap_uuid" "/dev/$vg/$lv_name" || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_SWAP_RECREATE_FAILED "lv_${lv_name}"; return 1; }
            rootpxe_console_message INFO "Swap ready: $vg/$lv_name."
            rootpxe_partition_progress_item "$rootpxe_partition_progress_restore_key" completed - "交换逻辑卷已重建"
            unset rootpxe_partition_progress_restore_key
            restored_lvs=$((restored_lvs + 1)); continue
        fi
        rootpxe_partition_progress_item "$rootpxe_partition_progress_restore_key" preparing 0 "准备写入逻辑卷"
        writeImage "$image_path/$lv_artifact" "/dev/$vg/$lv_name" || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_LV_IMAGE_RESTORE_FAILED "lv_${lv_name}_${lv_fs}"; return 1; }
        rootpxe_partition_progress_item "$rootpxe_partition_progress_restore_key" finalizing 100 "逻辑卷写入完成，正在校验"
        if [[ $lv_fs == xfs ]] && ! rootpxe_xfs_restore_postcheck "/dev/$vg/$lv_name"; then
            case ${rootpxe_xfs_restore_error:-post_restore_inconsistent} in
                dirty_log_replay_mount_failed) rootpxe_restore_lvm_fail LVM_XFS_DIRTY_LOG_REPLAY_MOUNT_FAILED "lv_${lv_name}" ;;
                dirty_log_replay_unmount_failed) rootpxe_restore_lvm_fail LVM_XFS_DIRTY_LOG_REPLAY_UNMOUNT_FAILED "lv_${lv_name}" ;;
                post_replay_check_failed) rootpxe_restore_lvm_fail LVM_XFS_POST_REPLAY_CHECK_FAILED "lv_${lv_name}" ;;
                post_restore_inconsistent) rootpxe_restore_lvm_fail LVM_XFS_POST_RESTORE_CHECK_FAILED "lv_${lv_name}" ;;
                device_mounted) rootpxe_restore_lvm_fail LVM_XFS_POST_RESTORE_DEVICE_MOUNTED "lv_${lv_name}" ;;
                mount_state_query_failed) rootpxe_restore_lvm_fail LVM_XFS_POST_RESTORE_MOUNT_STATE_FAILED "lv_${lv_name}" ;;
                temp_create_failed|temp_cleanup_failed) rootpxe_restore_lvm_fail LVM_XFS_POST_RESTORE_CLEANUP_FAILED "lv_${lv_name}" ;;
                *) rootpxe_restore_lvm_fail LVM_XFS_POST_RESTORE_CHECK_FAILED "lv_${lv_name}" ;;
            esac
            return 1
        fi
        if [[ $lv_fs == xfs && $lv_bytes -gt $current_size ]]; then
            xfs_mount=$(mktemp -d /tmp/rootpxe-xfs-grow.XXXXXX) || return 1
            rootpxe_run_logged_mutation mount "/dev/$vg/$lv_name" mount -t xfs -o rw,nouuid "/dev/$vg/$lv_name" "$xfs_mount" || { rootpxe_restore_lvm_fail LVM_XFS_GROW_MOUNT_FAILED "lv_${lv_name}"; return 1; }
            rootpxe_run_logged_mutation xfs_growfs "/dev/$vg/$lv_name" xfs_growfs "$xfs_mount" || { rootpxe_restore_lvm_fail LVM_XFS_GROW_FAILED "lv_${lv_name}"; return 1; }
            umount "$xfs_mount" || { rootpxe_restore_lvm_fail LVM_XFS_GROW_UNMOUNT_FAILED "lv_${lv_name}"; return 1; }
            rmdir "$xfs_mount" || return 1
            xfs_mount=""
        elif [[ $lv_fs != xfs ]]; then
            if rootpxe_run_logged_mutation e2fsck "/dev/$vg/$lv_name" e2fsck -pf "/dev/$vg/$lv_name"; then actual_size=0; else actual_size=$?; fi
            [[ $actual_size -eq 0 || $actual_size -eq 1 ]] || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_EXT_CHECK_FAILED "lv_${lv_name}_${actual_size}"; return 1; }
            rootpxe_run_logged_mutation resize2fs "/dev/$vg/$lv_name" resize2fs "/dev/$vg/$lv_name" || { rm -f "$lv_list"; rootpxe_restore_lvm_fail LVM_EXT_RESIZE_FAILED "lv_${lv_name}"; return 1; }
        fi
        actual_size=$(blockdev --getsize64 "/dev/$vg/$lv_name" 2>/dev/null) || { rootpxe_restore_lvm_fail LVM_LV_FINAL_SIZE_READ_FAILED "lv_${lv_name}"; return 1; }
        [[ $actual_size == "$lv_bytes" ]] || { rootpxe_restore_lvm_fail LVM_LV_FINAL_SIZE_MISMATCH "lv_${lv_name}"; return 1; }
        rootpxe_console_message INFO "Restored $vg/$lv_name."
        rootpxe_partition_progress_item "$rootpxe_partition_progress_restore_key" completed 100 "逻辑卷恢复完成"
        rootpxe_partition_progress_clear_current_item
        unset rootpxe_partition_progress_restore_key
        restored_lvs=$((restored_lvs + 1))
    done <"$lv_list"
    [[ $restored_lvs -eq $expected_lvs ]] || { rootpxe_restore_lvm_fail LVM_LV_LIST_COUNT_FAILED restored; return 1; }
    rootpxe_partition_progress_item "$parent_progress_key" completed - "LVM 物理卷及逻辑卷恢复完成"
    )
    rootpxe_restore_status_rc=$?
    if [[ $rootpxe_restore_status_rc -ne 0 && -r $rootpxe_restore_status_file ]]; then
        IFS='|' read -r rootpxe_restore_lvm_error_code rootpxe_restore_lvm_error_reason <"$rootpxe_restore_status_file" || true
    fi
    rm -f -- "$rootpxe_restore_status_file"
    if [[ $rootpxe_restore_status_rc -ne 0 && -r $plan ]]; then
        pv_part=$(jq -r '.pv.partitionNumber // empty' "$plan" 2>/dev/null)
        [[ $pv_part =~ ^[1-9][0-9]*$ ]] && rootpxe_partition_progress_item "d1:p${pv_part}" failed - "LVM 恢复失败"
    fi
    return "$rootpxe_restore_status_rc"
}

# Multi-group images retain the public v1 LVM arrays.  Runtime plans use a
# private groups[] wrapper so an old, single-object task snapshot remains
# readable while every new group can be preflighted independently.
rootpxe_validate_lvm_deployment_layout() {
    local schema_file="$1" layout_file="$2" partition_plan="$3" count row pv_uuid vg_uuid part vg_matches work rows_file mini_schema mini_layout group_plan combined
    local -A seen_plan_pv=() seen_pv_uuid=() seen_vg_uuid=()
    count=$(rootpxe_lvm_json_jq -er 'if (.lvm? | type) == "object" and (.lvm.pvs? | type) == "array" then (.lvm.pvs|length) else 0 end' "$schema_file" 2>/dev/null) || return 1
    [[ $count =~ ^[0-9]+$ ]] || return 1
    [[ $count -le 1 ]] && { rootpxe_validate_lvm_deployment_layout_single "$schema_file" "$layout_file" "$partition_plan"; return; }
    rootpxe_lvm_json_jq -e --slurpfile layout "$layout_file" '
      def storage: type == "string" and test("^[A-Za-z0-9._+-]{1,160}$");
      def ident: type == "string" and test("^[A-Za-z0-9._:+-]{1,160}$");
      .lvm as $s | ($layout[0].lvm // []) as $plans |
      ($s.pvs|length) as $n |
      ($s.version == 1 and $s.captureMode == "per_lv" and $s.resizePolicy == "grow_only" and
       ($s.pvs|type) == "array" and ($s.vgs|type) == "array" and ($s.vgs|length) == $n and
       ($plans|type) == "array" and ($plans|length) == $n and
       ([ $s.pvs[] | .partitionNumber ] | unique | length) == $n and
       ([ $s.pvs[] | .uuid ] | unique | length) == $n and
       ([ $s.vgs[] | .uuid ] | unique | length) == $n and
       ([ $s.vgs[] | .name ] | unique | length) == $n and
       ([ $s.vgs[] | .lvs[] | .uuid ] | unique | length) == ([ $s.vgs[] | .lvs[] ] | length) and
       ([ $s.vgs[] | .lvs[] | select(.artifact != "") | .artifact | ascii_downcase ] | unique | length) == ([ $s.vgs[] | .lvs[] | select(.artifact != "") ] | length) and
       ([ $plans[] | .volumes[]? | select(.mode == "remaining") ] | length) <= 1)
    ' "$schema_file" >/dev/null || return 1
    work=$(mktemp -d /tmp/rootpxe-resolved-lvm-groups.XXXXXX) || return 1
    chmod 700 "$work" || { rmdir "$work" 2>/dev/null || true; return 1; }
    rows_file="$work/pv-vg.rows"
    rootpxe_lvm_json_jq -r '.lvm as $l | $l.pvs[] | . as $pv | [$pv.uuid,$pv.vgUuid,($pv.partitionNumber|tostring),([$l.vgs[] | select(.uuid == $pv.vgUuid)] | length)] | @tsv' "$schema_file" >"$rows_file" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    [[ $(wc -l <"$rows_file") == "$count" ]] || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    while IFS=$'\t' read -r pv_uuid vg_uuid part vg_matches; do
        pv_uuid=$(rootpxe_lvm_trim "$pv_uuid"); vg_uuid=$(rootpxe_lvm_trim "$vg_uuid"); part=$(rootpxe_lvm_trim "$part")
        vg_matches=$(rootpxe_lvm_trim "$vg_matches")
        [[ $pv_uuid && $vg_uuid && $part =~ ^[1-9][0-9]*$ && $vg_matches == 1 && ${seen_pv_uuid[$pv_uuid]:-0} -eq 0 && ${seen_vg_uuid[$vg_uuid]:-0} -eq 0 && ${seen_plan_pv[$part]:-0} -eq 0 ]] || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
        seen_pv_uuid[$pv_uuid]=1; seen_vg_uuid[$vg_uuid]=1; seen_plan_pv[$part]=1
        mini_schema="$work/p${part}.schema.json"; mini_layout="$work/p${part}.layout.json"
        rootpxe_lvm_json_jq --arg pv "$pv_uuid" --arg vg "$vg_uuid" '.lvm |= (. + {pvs:[.pvs[] | select(.uuid == $pv)],vgs:[.vgs[] | select(.uuid == $vg)]})' "$schema_file" >"$mini_schema" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
        rootpxe_lvm_json_jq --argjson part "$part" '.lvm = [(.lvm // [])[] | select(.pvPartitionNumber == $part)]' "$layout_file" >"$mini_layout" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
        rootpxe_validate_lvm_deployment_layout_single "$mini_schema" "$mini_layout" "$partition_plan" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
        group_plan="$rootpxe_resolved_lvm_layout_file"
        [[ -r $group_plan ]] && cp -- "$group_plan" "$work/p${part}.plan.json" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
        rm -f -- "$group_plan"; unset rootpxe_resolved_lvm_layout_file
    done <"$rows_file"
    combined=$(mktemp /tmp/rootpxe-resolved-lvm.XXXXXX) || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    chmod 600 "$combined" || { rm -f -- "$combined" "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    rootpxe_lvm_json_jq -s '{groups:.}' "$work"/*.plan.json >"$combined" || { rm -f -- "$combined" "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true
    rootpxe_register_derived_layout_file "$combined"
    rootpxe_resolved_lvm_layout_file="$combined"; export rootpxe_resolved_lvm_layout_file
}

rootpxe_lvm_restore_metadata_binds_group() {
    local image_path="$1" plan="$2" plans="$3" pv vg_uuid vg_name cfg other_pv other_vg ids_file lvs_file expected_ids
    pv=$(rootpxe_lvm_json_jq -er '.pv.uuid' "$plan") || return 1
    vg_uuid=$(rootpxe_lvm_json_jq -er '.vg.uuid' "$plan") || return 1
    vg_name=$(rootpxe_lvm_json_jq -er '.vg.name' "$plan") || return 1
    cfg=$(rootpxe_lvm_json_jq -er '.pv.vgConfigArtifact' "$plan") || return 1
    [[ -r "$image_path/$cfg" ]] || return 1
    # vgcfgbackup contains the PV identifier inside its physical_volumes
    # stanza.  Require exactly one member there and reject a reference to a
    # different group from this immutable deployment plan.
    lvs_file=$(mktemp /tmp/rootpxe-lvm-vgcfg-lvs.XXXXXX) || return 1
    chmod 600 "$lvs_file" || { rm -f -- "$lvs_file"; return 1; }
    rootpxe_lvm_json_jq -r '.volumes[] | [.name,.uuid] | @tsv' "$plan" >"$lvs_file" || { rm -f -- "$lvs_file"; return 1; }
    # Parse the canonical vgcfgbackup hierarchy rather than accepting an
    # arbitrary comment containing a UUID.  The exact top-level VG, its id,
    # its sole PV stanza/id and the complete LV name/id set must agree with
    # the immutable plan before pvcreate is allowed.
    awk -v wanted_vg="$vg_name" -v wanted_vg_uuid="$vg_uuid" -v wanted_pv="$pv" '
      NR == FNR { sub(/\r$/, ""); if (NF != 2 || seen_name[$1]++ || seen_uuid[$2]++) bad=1; else { want_uuid[$1]=$2; want_count++ }; next }
      { sub(/\r$/, "") }
      /^[[:space:]]*#/ { next }
      {
        opens=gsub(/\{/, "{"); closes=gsub(/\}/, "}")
        if (depth == 0 && $0 ~ /^[[:space:]]*[A-Za-z0-9_.+-]+[[:space:]]*\{/) { top_count++; top_name=$0; sub(/^[[:space:]]*/, "", top_name); sub(/[[:space:]]*\{.*/, "", top_name) }
        if (depth == 1 && $0 ~ /^[[:space:]]*physical_volumes[[:space:]]*\{/) { section="pv"; section_depth=depth+1 }
        else if (depth == 1 && $0 ~ /^[[:space:]]*logical_volumes[[:space:]]*\{/) { section="lv"; section_depth=depth+1 }
        else if (section != "" && depth == section_depth && $0 ~ /^[[:space:]]*[A-Za-z0-9_.+-]+[[:space:]]*\{/) { entry=$0; sub(/^[[:space:]]*/, "", entry); sub(/[[:space:]]*\{.*/, "", entry); entry_depth=depth+1; if (section == "pv") pv_count++; else { lv_count++; if (!(entry in want_uuid)) bad=1; current_lv=entry } }
        if ($0 ~ /^[[:space:]]*id[[:space:]]*=[[:space:]]*"[^"]+"/) {
          value=$0; sub(/^[^"]*"/, "", value); sub(/".*/, "", value)
          if (depth == 1) { if (seen_root_id++) bad=1; root_id=value }
          else if (section == "pv" && depth == entry_depth) { if (seen_pv_id++) bad=1; pv_id=value; if (entry != "pv0" && entry !~ /^pv[0-9]+$/) bad=1 }
          else if (section == "lv" && depth == entry_depth) { if (current_lv == "" || value != want_uuid[current_lv] || seen_lv[current_lv]++ || seen_lv_id[value]++) bad=1; else found_lv++ }
          else bad=1
        }
        depth += opens - closes
        if (depth < 0) bad=1
        if (entry != "" && depth < entry_depth) { entry=""; entry_depth=0; current_lv="" }
        if (section != "" && depth < section_depth) { section=""; entry=""; entry_depth=0; current_lv="" }
      }
      END { exit(!bad && depth == 0 && top_count == 1 && top_name == wanted_vg && root_id == wanted_vg_uuid && pv_count == 1 && pv_id == wanted_pv && lv_count == want_count && found_lv == want_count ? 0 : 1) }
    ' "$lvs_file" "$image_path/$cfg" || { rm -f -- "$lvs_file"; return 1; }
    rm -f -- "$lvs_file"
    ids_file="${plans}.identities"
    rootpxe_lvm_json_jq -r '.groups[] | [.pv.uuid,.vg.uuid] | @tsv' "$plans" >"$ids_file" || return 1
    expected_ids=$(rootpxe_lvm_json_jq -er '.groups|length' "$plans") || { rm -f -- "$ids_file"; return 1; }
    [[ $expected_ids =~ ^[1-9][0-9]*$ && $(wc -l <"$ids_file") == "$expected_ids" ]] || { rm -f -- "$ids_file"; return 1; }
    while IFS=$'\t' read -r other_pv other_vg; do
        other_pv=$(rootpxe_lvm_trim "$other_pv"); other_vg=$(rootpxe_lvm_trim "$other_vg")
        [[ $other_pv == "$pv" && $other_vg == "$vg_uuid" ]] && continue
        ! grep -F -- "$other_pv" "$image_path/$cfg" >/dev/null 2>&1 || return 1
        ! grep -F -- "$other_vg" "$image_path/$cfg" >/dev/null 2>&1 || return 1
    done <"$ids_file"
    rm -f -- "$ids_file"
}

# Read-only barrier for every LVM group.  It intentionally runs before the
# partition table exists: metadata/payload binding and host-name/UUID conflicts
# must be rejected before any ordinary partition writer can start.
rootpxe_lvm_preflight_restore_groups() {
    # Run in a subshell so the EXIT trap always removes only this invocation's
    # private mktemp directory and cannot alter the caller's trap state.
    (
    local image_path="$1" target_disk="$2" original_plan="${rootpxe_resolved_lvm_layout_file:-}" plans work groups_file artifacts_file group index=0 count group_count payload_count pv vg_uuid vg_name pv_part pv_path pv_meta pvs_json vgs_json pvs_diag vgs_diag
    [[ -n $original_plan && -r $original_plan && -f $original_plan ]] || return 1
    work=$(mktemp -d /tmp/rootpxe-lvm-early-preflight.XXXXXX) || return 1
    [[ $work =~ ^/tmp/rootpxe-lvm-early-preflight\.[A-Za-z0-9]+$ && -d $work ]] || return 1
    chmod 700 "$work" || { rmdir -- "$work" 2>/dev/null || true; return 1; }
    rootpxe_lvm_early_preflight_cleanup() {
        [[ $work =~ ^/tmp/rootpxe-lvm-early-preflight\.[A-Za-z0-9]+$ && -d $work ]] || return 0
        rm -f -- "$work"/*
        rmdir -- "$work" 2>/dev/null || true
    }
    trap rootpxe_lvm_early_preflight_cleanup EXIT
    plans="$work/groups.json"
    if rootpxe_lvm_json_jq -e '.groups? | type == "array"' "$original_plan" >/dev/null 2>&1; then
        cp -- "$original_plan" "$plans" || return 1
    else
        rootpxe_lvm_json_jq -c '{groups:[.]}' "$original_plan" >"$plans" || return 1
    fi
    rootpxe_lvm_normalize_private_swap_artifacts "$plans" || return 1
    # Reject every malformed, incomplete, duplicate, or case-fold-colliding
    # artifact before looking at a target partition or asking for a permit.
    rootpxe_lvm_json_jq -e '
      def ident: type == "string" and test("^[A-Za-z0-9._:+-]{1,160}$");
      def vgname: type == "string" and test("^[A-Za-z0-9+_.][A-Za-z0-9+_.-]{0,126}$") and (. != ".") and (. != "..");
      def lvname: type == "string" and test("^[A-Za-z0-9+_.][A-Za-z0-9+_.-]{0,126}$") and (. != ".") and (. != "..") and
        (test("^(snapshot|pvmove)") | not) and
        (test("_cdata|_cmeta|_corig|_cpool|_cvol|_wcorig|_mimage|_mlog|_rimage|_rmeta|_tdata|_tmeta|_vdata|_imeta|_iorig|_pmspare|_vorigin") | not);
      def positive: type == "number" and . > 0 and floor == .;
      def artifact: type == "string" and test("^[A-Za-z0-9._+-]{1,255}$") and (. != ".") and (. != "..");
      .groups as $groups |
      ($groups | type == "array" and length > 0 and
       all($groups[];
         (.pv | type == "object") and (.vg | type == "object") and
         (.volumes | type == "array" and length > 0) and
         (.pv.uuid | ident) and (.pv.partitionNumber | positive) and
         (.pv.originalBytes | positive) and (.pv.artifact | artifact) and
         (.pv.vgConfigArtifact | artifact) and (.vg.uuid | ident) and
         (.vg.name | vgname) and (.vg.extentBytes | positive) and
         (.pvBytes | positive) and
         (.vg.name as $vg | all(.volumes[];
           (.name | lvname) and
           (($vg | gsub("-"; "--") | length) + 1 + (.name | gsub("-"; "--") | length) <= 127) and
           (.uuid | ident) and (.fs | type == "string") and
           (.resolvedBytes | positive) and
           (if .fs == "swap" then (.artifact | type == "string" and length == 0) and (.swapUuid | ident)
            else (.fs == "ext2" or .fs == "ext3" or .fs == "ext4" or .fs == "xfs") and (.artifact | artifact) and ((.swapUuid // "") == "")
            end))) and
         ([.volumes[].name] | unique | length) == (.volumes | length)) and
       ([$groups[].pv.uuid] | unique | length) == ($groups | length) and
       ([$groups[].pv.partitionNumber] | unique | length) == ($groups | length) and
       ([$groups[].vg.uuid] | unique | length) == ($groups | length) and
       ([$groups[].vg.name] | unique | length) == ($groups | length) and
       ([$groups[].volumes[].uuid] | unique | length) == ([$groups[].volumes[]] | length) and
       ([ $groups[] | .pv.uuid, .vg.uuid, (.volumes[].uuid) ] | unique | length) ==
       ([ $groups[] | .pv.uuid, .vg.uuid, (.volumes[].uuid) ] | length) and
       ([ $groups[] | .pv.artifact, .pv.vgConfigArtifact,
          (.volumes[] | select(.artifact != "") | .artifact) | ascii_downcase ] | unique | length) ==
       ([ $groups[] | .pv.artifact, .pv.vgConfigArtifact,
          (.volumes[] | select(.artifact != "") | .artifact) ] | length))
    ' "$plans" >/dev/null || return 1
    count=$(rootpxe_lvm_json_jq -er '.groups|length' "$plans") || return 1
    [[ $count =~ ^[1-9][0-9]*$ ]] || return 1
    groups_file="$work/groups.jsonl"
    rootpxe_lvm_json_jq -c '.groups[]' "$plans" >"$groups_file" || return 1
    [[ $(wc -l <"$groups_file") == "$count" ]] || return 1
    while IFS= read -r group; do
        index=$((index + 1))
        printf '%s\n' "$group" >"$work/g${index}.json" || return 1
        rootpxe_lvm_restore_metadata_binds_group "$image_path" "$work/g${index}.json" "$plans" || return 1
        pv=$(rootpxe_lvm_json_jq -er '.pv.uuid' "$work/g${index}.json") || return 1
        pv_meta=$(rootpxe_lvm_json_jq -er '.pv.artifact' "$work/g${index}.json") || return 1
        rootpxe_lvm_pv_sidecar_binds_uuid "$image_path/$pv_meta" "$pv" || return 1
        artifacts_file="$work/g${index}.artifacts"
        rootpxe_lvm_json_jq -r '.volumes[] | select(.fs != "swap") | .artifact' "$work/g${index}.json" >"$artifacts_file" || return 1
        payload_count=$(rootpxe_lvm_json_jq -er '[.volumes[] | select(.fs != "swap")] | length' "$work/g${index}.json") || return 1
        [[ $payload_count =~ ^[0-9]+$ && $(wc -l <"$artifacts_file") == "$payload_count" ]] || return 1
        while IFS= read -r pv_meta; do
            pv_meta=$(rootpxe_lvm_trim "$pv_meta")
            [[ -n $pv_meta && -r "$image_path/$pv_meta" ]] || return 1
        done <"$artifacts_file"
    done <"$groups_file"
    group_count=$index
    [[ $group_count -eq $count ]] || return 1
    pvs_diag="$work/pvs.err"; vgs_diag="$work/vgs.err"
    pvs_json=$(LC_ALL=C rootpxe_lvm_native pvs --reportformat json -o pv_name,pv_uuid,vg_name,vg_uuid 2>"$pvs_diag") || return 1
    vgs_json=$(LC_ALL=C rootpxe_lvm_native vgs --reportformat json -o vg_name,vg_uuid 2>"$vgs_diag") || return 1
    [[ ! -s $pvs_diag && ! -s $vgs_diag ]] || return 1
    rootpxe_lvm_json_jq -e 'type == "object" and (.report | type == "array" and length == 1) and
      (.report[0] | type == "object" and (.pv | type == "array") and
       all(.pv[]; type == "object" and (.pv_name | type == "string" and length > 0) and
                      (.pv_uuid | type == "string" and length > 0) and
                      (.vg_name | type == "string") and (.vg_uuid | type == "string")) and
       ([.pv[].pv_name] | unique | length) == (.pv | length) and
       ([.pv[].pv_uuid] | unique | length) == (.pv | length))' <<<"$pvs_json" >/dev/null || return 1
    rootpxe_lvm_json_jq -e 'type == "object" and (.report | type == "array" and length == 1) and
      (.report[0] | type == "object" and (.vg | type == "array") and
       all(.vg[]; type == "object" and (.vg_name | type == "string" and length > 0) and
                      (.vg_uuid | type == "string" and length > 0)) and
       ([.vg[].vg_uuid] | unique | length) == (.vg | length))' <<<"$vgs_json" >/dev/null || return 1
    for ((index=1; index<=group_count; index++)); do
        pv=$(rootpxe_lvm_json_jq -er '.pv.uuid' "$work/g${index}.json") || return 1
        vg_uuid=$(rootpxe_lvm_json_jq -er '.vg.uuid' "$work/g${index}.json") || return 1
        vg_name=$(rootpxe_lvm_json_jq -er '.vg.name' "$work/g${index}.json") || return 1
        pv_part=$(rootpxe_lvm_json_jq -er '.pv.partitionNumber' "$work/g${index}.json") || return 1
        pv_path=$(rootpxe_lvm_partition_path "$target_disk" "$pv_part") || return 1
        printf '%s\n%s\n' "$pvs_json" "$vgs_json" | rootpxe_lvm_json_jq -es \
          --arg target_disk "$target_disk" --arg path "$pv_path" --arg pv "$pv" --arg vg_uuid "$vg_uuid" --arg vg_name "$vg_name" '
          def on_target_disk($d):
            . == $d or
            (if ($d | test("[0-9]$"))
             then startswith($d + "p") and (.[($d|length)+1:] | test("^[1-9][0-9]*$"))
             else startswith($d) and (.[($d|length):] | test("^[1-9][0-9]*$"))
             end);
          (.[0].report[0].pv) as $pvs |
          (.[1].report[0].vg) as $vgs |
          ([$pvs[] | select(.pv_uuid == $pv or .vg_uuid == $vg_uuid or .vg_name == $vg_name)] as $pv_matches |
           all($pv_matches[]; . as $m |
             ($m.pv_name | on_target_disk($target_disk)) and
             all($pvs[] | select((($m.vg_uuid != "" and .vg_uuid == $m.vg_uuid) or ($m.vg_name != "" and .vg_name == $m.vg_name)));
               (.pv_name | on_target_disk($target_disk))))) and
          ([$vgs[] | select(.vg_uuid == $vg_uuid or .vg_name == $vg_name)] as $vg_matches |
           all($vg_matches[]; . as $g |
             ([$pvs[] | select(.vg_uuid == $g.vg_uuid or .vg_name == $g.vg_name)] as $members |
              ($members | length) > 0 and all($members[]; .pv_name | on_target_disk($target_disk)))))
        ' >/dev/null || return 1
    done
    )
}

rootpxe_lvm_deactivate_target_disk_vgs() {
    local disk="$1" pvs_json vgs_tsv vg_uuid vg_name deactivated=0
    [[ -n $disk ]] || return 1
    command -v pvs >/dev/null 2>&1 && command -v vgchange >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 0
    pvs_json=$(LC_ALL=C rootpxe_lvm_native pvs --reportformat json -o pv_name,vg_name,vg_uuid 2>/dev/null) || return 0
    vgs_tsv=$(rootpxe_lvm_json_jq -r --arg disk "$disk" '
      def on_target_disk($d):
        . == $d or
        (if ($d | test("[0-9]$"))
         then startswith($d + "p") and (.[($d|length)+1:] | test("^[1-9][0-9]*$"))
         else startswith($d) and (.[($d|length):] | test("^[1-9][0-9]*$"))
         end);
      (.report[0].pv? // []) as $pvs |
      [ $pvs[] | select((.vg_name // "") != "" and (.vg_uuid // "") != "") | {vg_uuid, vg_name} ] | unique_by(.vg_uuid + "\u0000" + .vg_name)[] |
      . as $g |
      select(([ $pvs[] | select(.vg_uuid == $g.vg_uuid or .vg_name == $g.vg_name) ] | length > 0) and
             ([ $pvs[] | select(.vg_uuid == $g.vg_uuid or .vg_name == $g.vg_name) ] | all(.pv_name | on_target_disk($disk)))) |
      [.vg_uuid, .vg_name] | @tsv
    ' <<<"$pvs_json" 2>/dev/null) || return 0
    while IFS=$'\t' read -r vg_uuid vg_name; do
        vg_uuid=${vg_uuid%$'\r'}; vg_name=${vg_name%$'\r'}
        [[ -n $vg_uuid && -n $vg_name ]] || continue
        rootpxe_lvm_safe_identifier "$vg_uuid" && rootpxe_lvm_validate_vg_name "$vg_name" || return 1
        rootpxe_run_logged_mutation vgchange "$vg_name" vgchange -an --select "vg_uuid=$vg_uuid" "$vg_name" || return 1
        deactivated=1
    done <<<"$vgs_tsv"
    if [[ $deactivated -eq 1 ]] && command -v udevadm >/dev/null 2>&1; then
        udevadm settle --timeout=5 >/dev/null 2>&1 || true
    fi
    return 0
}

rootpxe_target_disk_sysfs_name() {
    local disk="$1" resolved="" name=""
    [[ -n $disk ]] || return 1
    if [[ -e $disk || -L $disk ]]; then
        resolved=$(readlink -f -- "$disk" 2>/dev/null) || resolved="$disk"
    else
        resolved="$disk"
    fi
    name="${resolved#/dev/}"
    name="${name#/}"
    name="${name//\//!}"
    [[ -n $name && $name != . && $name != .. && $name =~ ^[A-Za-z0-9._!-]+$ ]] || return 1
    printf '%s\n' "$name"
}

rootpxe_target_disk_sysfs_nodes() {
    local sys_root="${ROOTPXE_SYSFS_ROOT:-/sys}" disk base child cname
    local -A seen=()
    for disk in "$@"; do
        base=$(rootpxe_target_disk_sysfs_name "$disk") || continue
        [[ -d $sys_root/class/block/$base ]] || continue
        if [[ -z ${seen[$base]:-} ]]; then
            seen[$base]=1
            printf '%s\n' "$base"
        fi
        for child in "$sys_root/class/block/$base"/*; do
            [[ -d $child && -e $child/partition ]] || continue
            cname="${child##*/}"
            [[ -n $cname && $cname != . && $cname != .. && -z ${seen[$cname]:-} ]] || continue
            seen[$cname]=1
            printf '%s\n' "$cname"
        done
    done
}

rootpxe_target_disk_holder_snapshot() {
    local sys_root="${ROOTPXE_SYSFS_ROOT:-/sys}" node entry hname line child cname
    local -a queue=() lines=() node_holders=()
    local -A visited=()
    while IFS= read -r node; do
        [[ -n $node && -z ${visited[$node]:-} ]] || continue
        visited[$node]=1
        queue+=("$node")
    done < <(rootpxe_target_disk_sysfs_nodes "$@")
    local idx=0
    while (( idx < ${#queue[@]} )); do
        node=${queue[$idx]}
        idx=$((idx + 1))
        node_holders=()
        for entry in "$sys_root/class/block/$node/holders"/*; do
            [[ -e $entry || -L $entry ]] || continue
            hname="${entry##*/}"
            [[ -n $hname && $hname != . && $hname != .. ]] || continue
            node_holders+=("$hname")
            if [[ -z ${visited[$hname]:-} ]]; then
                visited[$hname]=1
                queue+=("$hname")
            fi
        done
        for child in "$sys_root/class/block/$node"/*; do
            [[ -d $child && -e $child/partition ]] || continue
            cname="${child##*/}"
            [[ -n $cname && $cname != . && $cname != .. && -z ${visited[$cname]:-} ]] || continue
            visited[$cname]=1
            queue+=("$cname")
        done
        if (( ${#node_holders[@]} > 0 )); then
            local sorted_holders=""
            sorted_holders=$(printf '%s\n' "${node_holders[@]}" | LC_ALL=C sort -u | paste -sd, -)
            lines+=("node=$node holders=$sorted_holders")
        fi
    done
    (( ${#lines[@]} > 0 )) || return 1
    printf '%s\n' "${lines[@]}" | LC_ALL=C sort -u
    return 0
}

rootpxe_release_target_disk_holders() {
    local sys_root="${ROOTPXE_SYSFS_ROOT:-/sys}"
    local pass node entry hname child cname sname dm_name
    local -A allowed=() visited=() holders_set=() part_parent=()
    local -a queue=() holders_list=() actionable=()
    local released=0 has_holders=0 has_child_holder=0 stop_ok=0 detached=0
    rootpxe_target_holder_reason=""
    rootpxe_target_holders_remaining=""

    while IFS= read -r node; do
        [[ -n $node ]] || continue
        allowed[$node]=1
    done < <(rootpxe_target_disk_sysfs_nodes "$@")
    (( ${#allowed[@]} > 0 )) || return 0

    for ((pass = 1; pass <= 4; pass++)); do
        visited=()
        holders_set=()
        part_parent=()
        queue=()
        holders_list=()
        actionable=()
        released=0

        for node in "${!allowed[@]}"; do
            visited[$node]=1
            queue+=("$node")
        done
        local idx=0
        while (( idx < ${#queue[@]} )); do
            node=${queue[$idx]}
            idx=$((idx + 1))
            for entry in "$sys_root/class/block/$node/holders"/*; do
                [[ -e $entry || -L $entry ]] || continue
                hname="${entry##*/}"
                [[ -n $hname && $hname != . && $hname != .. ]] || continue
                if [[ -z ${allowed[$hname]:-} ]]; then
                    holders_set[$hname]=1
                fi
                if [[ -z ${visited[$hname]:-} ]]; then
                    visited[$hname]=1
                    queue+=("$hname")
                fi
            done
            for child in "$sys_root/class/block/$node"/*; do
                [[ -d $child && -e $child/partition ]] || continue
                cname="${child##*/}"
                [[ -n $cname && $cname != . && $cname != .. ]] || continue
                part_parent[$cname]="$node"
                if [[ -z ${allowed[$cname]:-} ]]; then
                    holders_set[$cname]=1
                fi
                if [[ -z ${visited[$cname]:-} ]]; then
                    visited[$cname]=1
                    queue+=("$cname")
                fi
            done
        done

        (( ${#holders_set[@]} > 0 )) || return 0
        mapfile -t holders_list < <(printf '%s\n' "${!holders_set[@]}" | LC_ALL=C sort -u)

        # Once rootpxe_require_unused_target_disks has confirmed the target
        # disk tree has no active mounts, swap, or writable FDs, reclaim all
        # reachable non-partition holders bottom-up (including cross-disk,
        # partial, or degraded MD/DM stacks). Target nodes in `allowed` are
        # never added to `holders_set` and are never stopped.
        for hname in "${holders_list[@]}"; do
            [[ -z ${part_parent[$hname]:-} && ! -e $sys_root/class/block/$hname/partition ]] || continue
            has_holders=0
            for entry in "$sys_root/class/block/$hname/holders"/*; do
                [[ -e $entry || -L $entry ]] || continue
                has_holders=1
                break
            done
            (( has_holders == 0 )) || continue
            has_child_holder=0
            for child in "$sys_root/class/block/$hname"/*; do
                [[ -d $child && -e $child/partition ]] || continue
                cname="${child##*/}"
                for entry in "$sys_root/class/block/$cname/holders"/*; do
                    [[ -e $entry || -L $entry ]] || continue
                    has_child_holder=1
                    break
                done
                (( has_child_holder == 0 )) || break
            done
            (( has_child_holder == 0 )) || continue
            actionable+=("$hname")
        done

        (( ${#actionable[@]} > 0 )) || break

        for hname in "${actionable[@]}"; do
            if [[ -e $sys_root/class/block/$hname/dm/name || $hname == dm-* ]]; then
                dm_name="/dev/$hname"
                if [[ -r $sys_root/class/block/$hname/dm/name ]]; then
                    local raw_dm=""
                    IFS= read -r raw_dm <"$sys_root/class/block/$hname/dm/name" 2>/dev/null || true
                    if [[ -n $raw_dm && $raw_dm != *[[:cntrl:]]* ]]; then
                        dm_name="$raw_dm"
                    fi
                fi
                if ! command -v dmsetup >/dev/null 2>&1; then
                    rootpxe_target_holder_reason=holder_release_failed
                    rootpxe_target_holders_remaining=$(printf '%s\n' "${holders_list[@]}" | paste -sd, -)
                    return 1
                fi
                if declare -F rootpxe_run_logged_mutation >/dev/null 2>&1; then
                    rootpxe_run_logged_mutation dmsetup "$hname" dmsetup remove "$dm_name"
                else
                    dmsetup remove "$dm_name" >/dev/null 2>&1
                fi || {
                    rootpxe_target_holder_reason=holder_release_failed
                    rootpxe_target_holders_remaining=$(printf '%s\n' "${holders_list[@]}" | paste -sd, -)
                    return 1
                }
                released=1
            elif [[ -e $sys_root/class/block/$hname/md || ( $hname == md* && ! -e $sys_root/class/block/$hname/partition ) ]]; then
                if ! command -v mdadm >/dev/null 2>&1; then
                    rootpxe_target_holder_reason=holder_release_failed
                    rootpxe_target_holders_remaining=$(printf '%s\n' "${holders_list[@]}" | paste -sd, -)
                    return 1
                fi
                stop_ok=0
                if declare -F rootpxe_run_logged_mutation >/dev/null 2>&1; then
                    rootpxe_run_logged_mutation mdadm "$hname" mdadm --stop "/dev/$hname"
                else
                    mdadm --stop "/dev/$hname" >/dev/null 2>&1
                fi && stop_ok=1
                if (( stop_ok == 0 )); then
                    detached=0
                    for entry in "$sys_root/class/block/$hname/slaves"/*; do
                        [[ -e $entry || -L $entry ]] || continue
                        sname="${entry##*/}"
                        [[ -n ${allowed[$sname]:-} ]] || continue
                        mdadm --fail "/dev/$hname" "/dev/$sname" >/dev/null 2>&1 || true
                        if mdadm --remove "/dev/$hname" "/dev/$sname" >/dev/null 2>&1; then
                            detached=1
                        fi
                    done
                    if (( detached == 1 )); then
                        if declare -F rootpxe_run_logged_mutation >/dev/null 2>&1; then
                            rootpxe_run_logged_mutation mdadm "$hname" mdadm --stop "/dev/$hname"
                        else
                            mdadm --stop "/dev/$hname" >/dev/null 2>&1
                        fi && stop_ok=1
                    fi
                    if (( stop_ok == 0 )); then
                        local still_held=0
                        for node in "${!allowed[@]}"; do
                            if [[ -e $sys_root/class/block/$node/holders/$hname || -L $sys_root/class/block/$node/holders/$hname ]]; then
                                still_held=1
                                break
                            fi
                        done
                        (( still_held == 0 )) && stop_ok=1
                    fi
                fi
                if (( stop_ok == 0 )); then
                    rootpxe_target_holder_reason=holder_release_failed
                    rootpxe_target_holders_remaining=$(printf '%s\n' "${holders_list[@]}" | paste -sd, -)
                    return 1
                fi
                released=1
            elif [[ -e $sys_root/class/block/$hname/loop || $hname == loop* ]]; then
                if ! command -v losetup >/dev/null 2>&1; then
                    rootpxe_target_holder_reason=holder_release_failed
                    rootpxe_target_holders_remaining=$(printf '%s\n' "${holders_list[@]}" | paste -sd, -)
                    return 1
                fi
                losetup -d "/dev/$hname" >/dev/null 2>&1 || {
                    rootpxe_target_holder_reason=holder_release_failed
                    rootpxe_target_holders_remaining=$(printf '%s\n' "${holders_list[@]}" | paste -sd, -)
                    return 1
                }
                released=1
            else
                rootpxe_target_holder_reason=unsupported_disk_holder
                rootpxe_target_holders_remaining=$(printf '%s\n' "${holders_list[@]}" | paste -sd, -)
                return 1
            fi
        done

        if (( released == 1 )); then
            if command -v udevadm >/dev/null 2>&1; then
                udevadm settle --timeout=5 >/dev/null 2>&1 || true
            fi
        else
            break
        fi
    done

    local remaining_snapshot=""
    if remaining_snapshot=$(rootpxe_target_disk_holder_snapshot "$@"); then
        rootpxe_target_holder_reason=${rootpxe_target_holder_reason:-active_disk_holders}
        rootpxe_target_holders_remaining=$(awk -F'holders=' 'NF>1{print $2}' <<<"$remaining_snapshot" | tr ',' '\n' | LC_ALL=C sort -u | paste -sd, -)
        return 1
    fi
    return 0
}

rootpxe_wipe_target_disk_signatures() {
    local dev_root="${ROOTPXE_DEV_ROOT:-/dev}" disk base node part_dev
    for disk in "$@"; do
        base=$(rootpxe_target_disk_sysfs_name "$disk") || continue
        while IFS= read -r node; do
            [[ -n $node && $node != "$base" ]] || continue
            part_dev="$dev_root/$node"
            if [[ -b $part_dev || -n ${ROOTPXE_DEV_ROOT:-} ]]; then
                command -v mdadm >/dev/null 2>&1 && mdadm --zero-superblock --force "$part_dev" >/dev/null 2>&1 || true
                command -v wipefs >/dev/null 2>&1 && wipefs -a "$part_dev" >/dev/null 2>&1 || true
            fi
        done < <(rootpxe_target_disk_sysfs_nodes "$disk")
        if [[ -b $disk || -n ${ROOTPXE_DEV_ROOT:-} ]]; then
            command -v mdadm >/dev/null 2>&1 && mdadm --zero-superblock --force "$disk" >/dev/null 2>&1 || true
            command -v wipefs >/dev/null 2>&1 && wipefs -a "$disk" >/dev/null 2>&1 || true
        fi
    done
    if command -v udevadm >/dev/null 2>&1; then
        udevadm settle --timeout=5 >/dev/null 2>&1 || true
    fi
    return 0
}

rootpxe_lvm_wipe_target_pvs() {
    local disk="$1" plan_file="${2:-}" pvs_json="" pv_paths="" pv_part pv_path fstype listed_in_pvs
    [[ -n $disk ]] || return 1
    rootpxe_lvm_deactivate_target_disk_vgs "$disk" || return 1
    if command -v pvs >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        pvs_json=$(LC_ALL=C rootpxe_lvm_native pvs --reportformat json -o pv_name,vg_name,vg_uuid 2>/dev/null) || pvs_json=""
    fi
    if [[ -n $plan_file && -r $plan_file ]] && command -v jq >/dev/null 2>&1; then
        while IFS= read -r pv_part; do
            pv_part=${pv_part%$'\r'}
            [[ $pv_part =~ ^[1-9][0-9]*$ ]] || continue
            pv_path=$(rootpxe_lvm_partition_path "$disk" "$pv_part") || continue
            pv_paths+="${pv_paths:+$'\n'}$pv_path"
        done < <(rootpxe_lvm_json_jq -r '(if (.groups? | type) == "array" then .groups[] else . end) | .pv.partitionNumber' "$plan_file" 2>/dev/null || true)
    elif [[ -n $pvs_json ]]; then
        pv_paths=$(rootpxe_lvm_json_jq -r --arg disk "$disk" '
          def on_target_disk($d):
            . == $d or
            (if ($d | test("[0-9]$"))
             then startswith($d + "p") and (.[($d|length)+1:] | test("^[1-9][0-9]*$"))
             else startswith($d) and (.[($d|length):] | test("^[1-9][0-9]*$"))
             end);
          (.report[0].pv? // []) as $pvs |
          $pvs[] | select(.pv_name | on_target_disk($disk)) | . as $pv |
          select((($pv.vg_name // "") == "" and ($pv.vg_uuid // "") == "") or
                 ([ $pvs[] | select((($pv.vg_uuid // "") != "" and .vg_uuid == $pv.vg_uuid) or
                                    (($pv.vg_name // "") != "" and .vg_name == $pv.vg_name)) ] |
                  all(.pv_name | on_target_disk($disk)))) |
          .pv_name
        ' <<<"$pvs_json" 2>/dev/null || true)
    fi
    while IFS= read -r pv_path; do
        pv_path=${pv_path%$'\r'}
        [[ -n $pv_path && -b $pv_path ]] || continue
        fstype=$(blkid -s TYPE -o value "$pv_path" 2>/dev/null | tr -d '\r\n' || true)
        listed_in_pvs=no
        if [[ -n $pvs_json ]] && rootpxe_lvm_json_jq -e --arg path "$pv_path" 'any((.report[0].pv? // [])[]; .pv_name == $path)' <<<"$pvs_json" >/dev/null 2>&1; then
            listed_in_pvs=yes
        fi
        [[ $fstype == LVM2_member || $listed_in_pvs == yes ]] || continue
        if command -v wipefs >/dev/null 2>&1; then
            wipefs -a "$pv_path" >/dev/null 2>&1 || return 1
        else
            dd if=/dev/zero of="$pv_path" bs=1M count=2 conv=notrunc >/dev/null 2>&1 || return 1
        fi
    done <<<"$pv_paths"
    if [[ -n $pv_paths ]] && command -v udevadm >/dev/null 2>&1; then
        udevadm settle --timeout=5 >/dev/null 2>&1 || true
    fi
    return 0
}

rootpxe_restore_lvm_volumes() {
    local image_path="$1" target_disk="$2" original_plan="${rootpxe_resolved_lvm_layout_file:-}" plans groups_file work group index=0 group_count
    [[ -r $original_plan ]] || { rootpxe_restore_lvm_error_code=LVM_RESTORE_PERMIT_FAILED; rootpxe_restore_lvm_error_reason=permit_or_plan; return 1; }
    work=$(mktemp -d /tmp/rootpxe-lvm-restore-groups.XXXXXX) || return 1
    chmod 700 "$work" || { rmdir "$work" 2>/dev/null || true; return 1; }
    plans="$work/groups.json"
    if rootpxe_lvm_json_jq -e '.groups? | type == "array"' "$original_plan" >/dev/null 2>&1; then
        cp -- "$original_plan" "$plans" || { rmdir "$work" 2>/dev/null || true; return 1; }
    else
        rootpxe_lvm_json_jq -c '{groups:[.]}' "$original_plan" >"$plans" || { rmdir "$work" 2>/dev/null || true; return 1; }
    fi
    rootpxe_lvm_normalize_private_swap_artifacts "$plans" || { rm -f -- "$plans"; rmdir "$work" 2>/dev/null || true; return 1; }
    rootpxe_lvm_json_jq -e '
      def ident: type == "string" and test("^[A-Za-z0-9._:+-]{1,160}$");
      def storage: type == "string" and test("^[A-Za-z0-9._+-]{1,255}$") and (. != ".") and (. != "..");
      def vgname: type == "string" and test("^[A-Za-z0-9+_.][A-Za-z0-9+_.-]{0,126}$") and (. != ".") and (. != "..");
      def lvname: type == "string" and test("^[A-Za-z0-9+_.][A-Za-z0-9+_.-]{0,126}$") and (. != ".") and (. != "..") and
        (test("^(snapshot|pvmove)") | not) and
        (test("_cdata|_cmeta|_corig|_cpool|_cvol|_wcorig|_mimage|_mlog|_rimage|_rmeta|_tdata|_tmeta|_vdata|_imeta|_iorig|_pmspare|_vorigin") | not);
      .groups as $groups | ($groups|type == "array" and length > 0 and
       all($groups[]; (.pv|type == "object") and (.vg|type == "object") and (.volumes|type == "array" and length > 0) and (.pv.uuid|ident) and (.vg.uuid|ident) and (.vg.name|vgname) and (.pv.partitionNumber|type == "number" and floor == . and . >= 1) and (.pv.artifact|storage) and (.pv.vgConfigArtifact|storage) and (.vg.name as $vg | all(.volumes[]; (.name|lvname) and (($vg | gsub("-"; "--") | length) + 1 + (.name | gsub("-"; "--") | length) <= 127)))) and
       ([$groups[].pv.uuid]|unique|length) == ($groups|length) and
       ([$groups[].pv.partitionNumber]|unique|length) == ($groups|length) and
       ([$groups[].vg.uuid]|unique|length) == ($groups|length) and
       ([$groups[].vg.name]|unique|length) == ($groups|length) and
       ([$groups[].volumes[].uuid]|unique|length) == ([$groups[].volumes[]]|length) and
       ([ $groups[] | .pv.uuid, .vg.uuid, (.volumes[].uuid) ] | unique | length) ==
       ([ $groups[] | .pv.uuid, .vg.uuid, (.volumes[].uuid) ] | length) and
       ([ $groups[] | .pv.artifact,.pv.vgConfigArtifact,(.volumes[] | select(.artifact != "") | .artifact) | ascii_downcase ] | unique | length) == ([ $groups[] | .pv.artifact,.pv.vgConfigArtifact,(.volumes[] | select(.artifact != "") | .artifact) ] | length))
    ' "$plans" >/dev/null || { rm -f -- "$plans"; rmdir "$work" 2>/dev/null || true; return 1; }
    groups_file="$work/groups.jsonl"
    rootpxe_lvm_json_jq -c '.groups[]' "$plans" >"$groups_file" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    group_count=$(rootpxe_lvm_json_jq -er '.groups|length' "$plans") || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    [[ $group_count =~ ^[1-9][0-9]*$ && $(wc -l <"$groups_file") == "$group_count" ]] || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    while IFS= read -r group; do
        index=$((index + 1)); printf '%s\n' "$group" >"$work/g${index}.json" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
        rootpxe_lvm_restore_metadata_binds_group "$image_path" "$work/g${index}.json" "$plans" || { rootpxe_restore_lvm_error_code=LVM_RESTORE_METADATA_MISMATCH; rootpxe_restore_lvm_error_reason=group_metadata; rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    done <"$groups_file"
    # All restorefiles are structurally bound before the first single-group
    # plan preflight.  A later foreign/corrupt metadata file therefore cannot
    # leave an earlier group even provisionally prepared for writing.
    for ((index=1; index<=group_count; index++)); do
        rootpxe_resolved_lvm_layout_file="$work/g${index}.json" rootpxe_lvm_restore_preflight_only=yes rootpxe_restore_lvm_volumes_single "$image_path" "$target_disk" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    done
    for ((index=1; index<=group_count; index++)); do
        rootpxe_resolved_lvm_layout_file="$work/g${index}.json" rootpxe_lvm_restore_preflight_only=no rootpxe_restore_lvm_volumes_single "$image_path" "$target_disk" || { rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true; return 1; }
    done
    rootpxe_resolved_lvm_layout_file="$original_plan"; export rootpxe_resolved_lvm_layout_file
    rm -f -- "$work"/*; rmdir "$work" 2>/dev/null || true
    return 0
}

rootpxe_sfdisk_layout_fingerprint() {
    local table_file="$1"
    [[ -r $table_file ]] || return 1
    # sfdisk dumps may normalize GUID casing and reorder partition lines.  Keep
    # those presentation details out of the comparison, but retain every
    # partition identity and geometry field that PXEOS supplies to sfdisk.
    awk '
      function trim(value) { gsub(/\r/, "", value); sub(/^[[:space:]]+/, "", value); sub(/[[:space:]]+$/, "", value); return value }
      function value_for(text, key,    pattern,value,end) {
        pattern = "(^|,)[[:space:]]*" key "="
        if (!match(text, pattern)) return "<absent>"
        value = substr(text, RSTART + RLENGTH)
        if (substr(value, 1, 1) == "\"") {
          value = substr(value, 2)
          end = index(value, "\"")
          if (end == 0) return "<invalid>"
          return "\"" substr(value, 1, end - 1) "\""
        }
        sub(/,.*/, "", value)
        return trim(value)
      }
      function flag_for(text, key,    pattern) {
        pattern = "(^|,)[[:space:]]*" key "([[:space:]]*,|[[:space:]]*$)"
        return match(text, pattern) ? "true" : "<absent>"
      }
      /^label:[[:space:]]*/ { value=trim($2); if (++labels != 1 || value !~ /^(gpt|dos)$/) bad=1; table=tolower(value); print "header\tlabel\t" table; next }
      /^label-id:[[:space:]]*/ { value=trim($2); if (++label_ids != 1 || (value !~ /^[0-9A-Fa-f-]+$/ && value !~ /^0x[0-9A-Fa-f]+$/)) bad=1; print "header\tlabel-id\t" tolower(value); next }
      /^device:[[:space:]]*/ { value=trim($2); if (++devices != 1 || index(value, "/dev/") != 1) bad=1; print "header\tdevice\t" value; next }
      /^unit:[[:space:]]*/ { value=trim($2); if (++units != 1 || value != "sectors") bad=1; print "header\tunit\t" value; next }
      /^first-lba:[[:space:]]*/ { value=trim($2); if (++firsts != 1 || value !~ /^[1-9][0-9]*$/) bad=1; print "header\tfirst-lba\t" value; next }
      /^last-lba:[[:space:]]*/ { value=trim($2); if (++lasts != 1 || value !~ /^[1-9][0-9]*$/) bad=1; print "header\tlast-lba\t" value; next }
      /^sector-size:[[:space:]]*/ { value=trim($2); if (++sectors != 1 || value !~ /^[1-9][0-9]*$/) bad=1; print "header\tsector-size\t" value; next }
      /start=/ {
        path=$1; number=path
        if (!sub(/^.*[^0-9]/, "", number) || number !~ /^[1-9][0-9]*$/ || seen[number]++) { bad=1; next }
        text=$0; sub(/^[^:]*:[[:space:]]*/, "", text)
        start=value_for(text, "start"); size=value_for(text, "size"); type=value_for(text, "type"); uuid=value_for(text, "uuid"); name=value_for(text, "name"); attrs=value_for(text, "attrs"); bootable=flag_for(text, "bootable")
        if (start !~ /^(0|[1-9][0-9]*)$/ || size !~ /^[1-9][0-9]*$/ || type == "<invalid>" || uuid == "<invalid>" || name == "<invalid>" || attrs == "<invalid>" || bootable == "<invalid>") { bad=1; next }
        print "partition\t" sprintf("%010d", number) "\tstart=" start "\tsize=" size "\ttype=" tolower(type) "\tuuid=" tolower(uuid) "\tname=" name "\tattrs=" attrs "\tbootable=" tolower(bootable)
        parts++
      }
      END {
        if (labels != 1 || devices != 1 || units != 1 || sectors != 1 || parts < 1) bad=1
        if (table == "gpt" && (label_ids != 1 || firsts != 1 || lasts != 1)) bad=1
        if (bad) exit 1
      }' "$table_file" | LC_ALL=C sort
    return "${PIPESTATUS[0]}"
}

rootpxe_layout_readback_failed() {
    local reason="$1"
    rootpxe_layout_readback_reason="$reason"
    rootpxe_layout_apply_code=LAYOUT_READBACK_FAILED
    rootpxe_layout_apply_reason="sfdisk_${reason}"
    rootpxe_cleanup_deployment_partition_file
    # Field names and the normalized mismatch class are safe to display; raw
    # partition data is deliberately kept out of task logs.
    rootpxe_task_console_failure ERROR "Deployment layout readback mismatch: $reason" 'CODE=LAYOUT_READBACK_FAILED'
    rootpxe_stage layout_apply "Deployment layout readback mismatch: $reason"
    return 1
}

rootpxe_layout_apply_failed() {
    local code="$1" reason="$2" diagnostics="${3:-}" name='' raw_diagnostic
    rootpxe_layout_apply_code="$code"
    rootpxe_layout_apply_reason="$reason"
    rootpxe_layout_diagnostics_file=''
    rootpxe_cleanup_deployment_partition_file
    if [[ -n $diagnostics ]]; then
        case $code in SFDISK_WRITE_FAILED) name=sfdisk-write.log ;; PARTPROBE_FAILED) name=partition-reread.log ;; SFDISK_DUMP_FAILED) name=sfdisk-dump.log ;; esac
        if [[ -n $name ]] && rootpxe_log_publish "$name" "$diagnostics" "$code"; then
            rootpxe_layout_diagnostics_file="/tmp/log/$name"
        else printf '[WARN]  Diagnostic log: unavailable.\n' >&2; fi
        rm -f -- "$diagnostics"
        diagnostics=$rootpxe_layout_diagnostics_file
    fi
    # Do not print the partition table: sfdisk stderr is retained only in the
    # protected diagnostic file, while task logs receive a stable phase code.
    raw_diagnostic="Deployment layout apply failed: $code ($reason)${diagnostics:+; diagnostics: $diagnostics}"
    rootpxe_task_console_failure ERROR "$raw_diagnostic" "PXEOS_STAGE=layout_apply CODE=$code REASON=$reason"
    rootpxe_stage layout_apply "$raw_diagnostic"
    return 1
}

rootpxe_require_single_disk_layout_metadata() {
    local partition_file="$1" schema_file="$2" layout_file="$3"
    rootpxe_layout_metadata_reason=""
    [[ -r $partition_file ]] || { rootpxe_layout_metadata_reason=partition_table_missing; return 1; }
    [[ -r $schema_file ]] || { rootpxe_layout_metadata_reason=original_schema_missing; return 1; }
    [[ -r $layout_file ]] || { rootpxe_layout_metadata_reason=deployment_layout_missing; return 1; }
}

rootpxe_restore_deployment_boot_code() {
    local disk="$1" disk_number="$2" image_path="$3" schema_file="$4" table boot_file size logical first_start expected_sectors expected_bytes restore_embedding=no
    [[ -n $disk && $disk_number =~ ^[1-9][0-9]*$ && -d $image_path && -r $schema_file ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    table=$(jq -er '.partitionTable' "$schema_file" 2>/dev/null) || return 1
    [[ $table == gpt || $table == mbr ]] || return 1
    logical=$(jq -er '.logicalSectorBytes // 512 | if type == "number" and . > 0 and floor == . then . else error("invalid logical sector size") end' "$schema_file" 2>/dev/null) || return 1
    first_start=$(jq -er '[.partitions[]? | select((.startSectors | type) == "number" and .startSectors > 0 and (.startSectors | floor) == .startSectors) | .startSectors] | min // error("missing first partition")' "$schema_file" 2>/dev/null) || return 1
    [[ $logical =~ ^[1-9][0-9]*$ && $first_start =~ ^[1-9][0-9]*$ ]] || return 1
    expected_sectors=$first_start
    [[ $expected_sectors -gt 2048 ]] && expected_sectors=2048
    [[ $expected_sectors -eq 8 || $expected_sectors -eq 63 ]] && expected_sectors=1
    expected_bytes=$((expected_sectors * logical))
    case $table in
        gpt)
            # dN.mbr is an sgdisk GPT backup, not the raw boot sector.  The
            # separate GRUB capture is the only safe GPT source; its absence
            # is normal for UEFI Windows/Linux and must be a no-op.
            boot_file="$image_path/d${disk_number}.grub.mbr"
            [[ -e $boot_file ]] || return 0
            ;;
        mbr)
            boot_file="$image_path/d${disk_number}.mbr"
            [[ -e "$image_path/d${disk_number}.has_grub" ]] && restore_embedding=yes
            ;;
    esac
    [[ -r $boot_file ]] || return 1
    size=$(wc -c <"$boot_file" 2>/dev/null) || return 1
    [[ $size =~ ^[0-9]+$ && $size -eq $expected_bytes && $size -ge 512 ]] || return 1
    # sfdisk has already written the final MBR/GPT metadata.  Restore only the
    # boot-code region and never the MBR partition entries (446-511), so this
    # cannot reintroduce the source disk layout after it has been resolved for
    # the target disk.
    rootpxe_require_unused_target_disks "$disk" || return 1
    dd if="$boot_file" of="$disk" bs=1 count=440 conv=notrunc >/dev/null 2>&1 || return 1
    [[ $restore_embedding == yes && $expected_bytes -gt $logical ]] || return 0
    # saveGRUB captures only the pre-first-partition region.  Keep the final
    # MBR entries/signature at 440-511 intact, then restore only the captured
    # embedding area up to (never into) the first final partition.
    rootpxe_require_unused_target_disks "$disk" || return 1
    dd if="$boot_file" of="$disk" bs=1 skip="$logical" seek="$logical" count=$((expected_bytes - logical)) conv=notrunc >/dev/null 2>&1
}

rootpxe_apply_deployment_layout() {
    local disk="$1" template="$2" map output output_dir verify expected actual expected_numbers actual_numbers logical disk_bytes total_sectors table template_sector first_lba= last_lba= backup_sectors= is_gpt=0 write_stderr partprobe_stderr dump_stderr reread_attempt reread_max=5 reread_ok=0 number start size extra
    rootpxe_layout_apply_code=""
    rootpxe_layout_apply_reason=""
    rootpxe_layout_diagnostics_file=""
    [[ -r ${rootpxe_resolved_layout_file:-} && -r $template ]] || { rootpxe_layout_apply_failed LAYOUT_METADATA_INVALID layout_or_partition_template_missing; return 1; }
    logical=$(blockdev --getss "$disk" 2>/dev/null) || { rootpxe_layout_apply_failed LAYOUT_TARGET_GEOMETRY_UNAVAILABLE logical_sector_size_unavailable; return 1; }
    disk_bytes=$(blockdev --getsize64 "$disk" 2>/dev/null) || { rootpxe_layout_apply_failed LAYOUT_TARGET_GEOMETRY_UNAVAILABLE disk_size_unavailable; return 1; }
    [[ $logical =~ ^[1-9][0-9]*$ && $disk_bytes =~ ^[1-9][0-9]*$ ]] || { rootpxe_layout_apply_failed LAYOUT_TARGET_GEOMETRY_INVALID invalid_target_geometry; return 1; }
    (( logical <= 9223372036854775807 && disk_bytes <= 9223372036854775807 && disk_bytes % logical == 0 )) || { rootpxe_layout_apply_failed LAYOUT_TARGET_GEOMETRY_INVALID unaligned_target_geometry; return 1; }
    total_sectors=$((disk_bytes / logical))
    (( total_sectors > 0 )) || { rootpxe_layout_apply_failed LAYOUT_TARGET_GEOMETRY_INVALID zero_target_sectors; return 1; }
    table=$(awk '/^label:/{print tolower($2); count++} END{if(count != 1) exit 1}' "$template") || { rootpxe_layout_apply_failed LAYOUT_TEMPLATE_INVALID partition_table_type_missing; return 1; }
    [[ $table == gpt || $table == dos ]] || { rootpxe_layout_apply_failed LAYOUT_TEMPLATE_INVALID unsupported_partition_table_type; return 1; }
    [[ $table != dos ]] || table=mbr
    rootpxe_validate_partition_lba_contract "$table" "$rootpxe_resolved_layout_file" resolvedSectors || { rootpxe_layout_apply_failed LAYOUT_PLAN_INVALID mbr_or_gpt_partition_contract; return 1; }
    template_sector=$(awk '/^sector-size:/{print $2; count++} END{if(count != 1) exit 1}' "$template") || { rootpxe_layout_apply_failed LAYOUT_TEMPLATE_INVALID sector_size_missing; return 1; }
    [[ $template_sector =~ ^[1-9][0-9]*$ && $template_sector == "$logical" ]] || { rootpxe_layout_apply_failed LAYOUT_TEMPLATE_INVALID sector_size_mismatch; return 1; }
    if [[ $table == gpt ]]; then
        is_gpt=1
        first_lba=$(awk '/^first-lba:/{print $2; count++} END{if(count != 1) exit 1}' "$template") || { rootpxe_layout_apply_failed LAYOUT_TEMPLATE_INVALID gpt_first_lba_missing; return 1; }
        [[ $first_lba =~ ^[1-9][0-9]*$ ]] || { rootpxe_layout_apply_failed LAYOUT_TEMPLATE_INVALID gpt_first_lba_invalid; return 1; }
        backup_sectors=$(rootpxe_gpt_backup_sectors "$template" "$logical") || { rootpxe_layout_apply_failed LAYOUT_TEMPLATE_INVALID gpt_table_length_invalid; return 1; }
        (( first_lba < total_sectors && total_sectors - backup_sectors - 1 >= first_lba )) || { rootpxe_layout_apply_failed LAYOUT_TARGET_GEOMETRY_INVALID gpt_usable_lba_unavailable; return 1; }
        last_lba=$((total_sectors - backup_sectors - 1))
    fi
    map=$(mktemp /tmp/rootpxe-layout-map.XXXXXX) || { rootpxe_layout_apply_failed LAYOUT_PLAN_FAILED map_file_create_failed; return 1; }
    rootpxe_cleanup_deployment_partition_file
    if [[ ${rootpxe_deployment_layout_changed:-yes} == yes ]]; then
        output_dir=$(umask 077; mktemp -d /tmp/rootpxe-deployment-layout.XXXXXX) || { rm -f "$map"; rootpxe_layout_apply_failed LAYOUT_TEMPLATE_REWRITE_FAILED output_file_create_failed; return 1; }
        output="$output_dir/d1.deployment.partitions"
        : >"$output" || { rm -rf "$output_dir" "$map"; rootpxe_layout_apply_failed LAYOUT_TEMPLATE_REWRITE_FAILED output_file_create_failed; return 1; }
        rootpxe_deployment_partition_file="$output"
    else
        output=$(mktemp /tmp/rootpxe-layout-sfdisk.XXXXXX) || { rm -f "$map"; rootpxe_layout_apply_failed LAYOUT_TEMPLATE_REWRITE_FAILED output_file_create_failed; return 1; }
    fi
    export rootpxe_deployment_partition_file
    chmod 600 "$map" "$output"
    jq -r '.[] | [.number,.startSectors,.resolvedSectors] | @tsv' "$rootpxe_resolved_layout_file" >"$map" || { rm -f "$map" "$output"; rootpxe_layout_apply_failed LAYOUT_PLAN_INVALID layout_map_parse_failed; return 1; }
    while IFS=$'\t' read -r number start size extra; do
        size=${size%$'\r'}
        extra=${extra%$'\r'}
        [[ -n $number && -z ${extra:-} && $number =~ ^[1-9][0-9]*$ && $start =~ ^(0|[1-9][0-9]*)$ && $size =~ ^[1-9][0-9]*$ ]] || { rm -f "$map" "$output"; rootpxe_layout_apply_failed LAYOUT_PLAN_INVALID invalid_partition_plan_entry; return 1; }
        (( number <= 2147483647 && start < total_sectors && size <= total_sectors - start )) || { rm -f "$map" "$output"; rootpxe_layout_apply_failed LAYOUT_PLAN_INVALID partition_plan_exceeds_target; return 1; }
        (( is_gpt == 0 || (start >= first_lba && start + size - 1 <= last_lba) )) || { rm -f "$map" "$output"; rootpxe_layout_apply_failed LAYOUT_PLAN_INVALID partition_plan_exceeds_gpt_usable_range; return 1; }
    done <"$map"
    awk -F'\t' 'NF != 3 || seen[$1]++ {exit 1} END {exit (NR > 0 ? 0 : 1)}' "$map" || { rm -f "$map" "$output"; rootpxe_layout_apply_failed LAYOUT_PLAN_INVALID partition_plan_numbers_invalid; return 1; }
    expected_numbers=$(awk -F'\t' '{print $1}' "$map" | sort -n | tr '\n' ' ')
    actual_numbers=$(awk '/start=/ {n=$1; sub(/^.*[^0-9]/,"",n); print n}' "$template" | sort -n | tr '\n' ' ')
    [[ $expected_numbers == "$actual_numbers" ]] || { rm -f "$map" "$output"; rootpxe_layout_apply_failed LAYOUT_PLAN_INVALID partition_plan_numbers_mismatch; return 1; }
    awk -v map="$map" -v disk="$disk" -v logical="$logical" -v is_gpt="$is_gpt" -v last_lba="$last_lba" '
      function partition_path(number) { return disk ((disk ~ /[0-9]$/) ? "p" number : number) }
      BEGIN { while ((getline < map) > 0) { split($0,a,"\t"); starts[a[1]]=a[2]; sizes[a[1]]=a[3]; expected++ } close(map) }
      /^device:[[:space:]]*/ { devices++; print "device: " disk; next }
      /^sector-size:[[:space:]]*/ { sectors++; print "sector-size: " logical; next }
      /^first-lba:[[:space:]]*/ { firsts++; print; next }
      /^last-lba:[[:space:]]*/ { lasts++; if (is_gpt) { print "last-lba: " last_lba; next } print; next }
      /start=/ { line=$0; dev=$1; n=dev; sub(/^.*[^0-9]/,"",n); if (!(n in starts) || seen[n]++) exit 20;
        sub(/^[^[:space:]]+/, partition_path(n), line);
        sub(/start=[[:space:]]*[0-9]+/, "start=" sprintf("%12.0f", starts[n]), line);
        sub(/size=[[:space:]]*[0-9]+/, "size=" sprintf("%12.0f", sizes[n]), line); print line; parts++; next }
      { print }
      END { if (devices != 1 || sectors != 1 || parts != expected || (is_gpt && (firsts != 1 || lasts != 1))) exit 21 }' "$template" >"$output" || { rm -f "$map" "$output"; rootpxe_layout_apply_failed LAYOUT_TEMPLATE_REWRITE_FAILED sfdisk_template_rewrite_failed; return 1; }
    rootpxe_log_raw_file || { rm -f "$map" "$output"; rootpxe_layout_apply_failed SFDISK_WRITE_FAILED write_diagnostic_create_failed; return 1; }
    write_stderr=$rootpxe_log_raw_path
    chmod 600 "$write_stderr"
    # Let this n-layout path own the kernel reread.  util-linux otherwise
    # requests BLKRRPART as part of sfdisk, where transient device busy races
    # lose the original error context before the bounded retry below can run.
    rootpxe_require_unused_target_disks "$disk" || { rm -f "$map" "$output" "$write_stderr"; return 1; }
    flock "$disk" sfdisk --no-reread --no-tell-kernel "$disk" <"$output" >/dev/null 2>"$write_stderr" || { rm -f "$map" "$output"; rootpxe_layout_apply_failed SFDISK_WRITE_FAILED sfdisk_write_failed "$write_stderr"; return 1; }
    rootpxe_log_publish sfdisk-write.log "$write_stderr" sfdisk_write || printf '[WARN]  Diagnostic log: unavailable.\n' >&2
    rm -f "$write_stderr"
    rootpxe_log_raw_file || { rm -f "$map" "$output"; rootpxe_layout_apply_failed PARTPROBE_FAILED diagnostic_create_failed; return 1; }
    partprobe_stderr=$rootpxe_log_raw_path
    chmod 600 "$partprobe_stderr"
    # Kernel partition-table reread is the synchronization point after the
    # no-reread sfdisk write.  It can transiently fail while udev observes the
    # new GPT; retry a short, fixed number of times without weakening the
    # later dump and semantic readback checks.
    for ((reread_attempt = 1; reread_attempt <= reread_max; reread_attempt++)); do
        udevadm settle --timeout=5 >/dev/null 2>>"$partprobe_stderr" || :
        if blockdev --rereadpt "$disk" >/dev/null 2>>"$partprobe_stderr"; then
            reread_ok=1
            break
        fi
        (( reread_attempt < reread_max )) && sleep 1
    done
    if [[ $reread_ok -ne 1 ]]; then
        if declare -F rootpxe_target_disk_holder_snapshot >/dev/null 2>&1; then
            local holder_snapshot=""
            if holder_snapshot=$(rootpxe_target_disk_holder_snapshot "$disk") && [[ -n $holder_snapshot ]]; then
                printf 'active holders on %s:\n%s\n' "$disk" "$holder_snapshot" >>"$partprobe_stderr"
            fi
        fi
        rm -f "$map" "$output"
        rootpxe_layout_apply_failed PARTPROBE_FAILED partition_table_reread_failed "$partprobe_stderr"
        return 1
    fi
    rootpxe_log_publish partition-reread.log "$partprobe_stderr" partition_reread || printf '[WARN]  Diagnostic log: unavailable.\n' >&2
    rm -f "$partprobe_stderr"
    verify=$(mktemp /tmp/rootpxe-layout-verify.XXXXXX) || { rm -f "$map" "$output"; rootpxe_layout_apply_failed SFDISK_DUMP_FAILED verify_file_create_failed; return 1; }
    expected=$(mktemp /tmp/rootpxe-layout-expected.XXXXXX) || { rm -f "$map" "$output" "$verify"; rootpxe_layout_apply_failed LAYOUT_READBACK_FAILED expected_file_create_failed; return 1; }
    actual=$(mktemp /tmp/rootpxe-layout-actual.XXXXXX) || { rm -f "$map" "$output" "$verify" "$expected"; rootpxe_layout_apply_failed LAYOUT_READBACK_FAILED actual_file_create_failed; return 1; }
    chmod 600 "$expected" "$actual"
    rootpxe_log_raw_file || { rm -f "$map" "$output" "$verify" "$expected" "$actual"; rootpxe_layout_apply_failed SFDISK_DUMP_FAILED dump_diagnostic_create_failed; return 1; }
    dump_stderr=$rootpxe_log_raw_path
    chmod 600 "$dump_stderr"
    flock "$disk" sfdisk -d "$disk" >"$verify" 2>"$dump_stderr" || { rm -f "$map" "$output" "$verify" "$expected" "$actual"; rootpxe_layout_apply_failed SFDISK_DUMP_FAILED sfdisk_dump_failed "$dump_stderr"; return 1; }
    rootpxe_log_publish sfdisk-dump.log "$dump_stderr" sfdisk_dump || printf '[WARN]  Diagnostic log: unavailable.\n' >&2
    rm -f "$dump_stderr"
    awk -v disk="$disk" -v logical="$logical" -v is_gpt="$is_gpt" -v last_lba="$last_lba" '
      /^device:[[:space:]]*/ { devices++; if ($2 != disk) exit 1 }
      /^sector-size:[[:space:]]*/ { sectors++; if ($2 != logical) exit 1 }
      /^last-lba:[[:space:]]*/ { lasts++; if (is_gpt && $2 != last_lba) exit 1 }
      END { if (devices != 1 || sectors != 1 || (is_gpt && lasts != 1)) exit 1 }' "$verify" || { rm -f "$map" "$output" "$verify" "$expected" "$actual"; rootpxe_layout_readback_failed header_geometry; return 1; }
    actual_numbers=$(awk '/start=/ {n=$1; sub(/^.*[^0-9]/,"",n); print n}' "$verify" | sort -n | tr '\n' ' ')
    [[ $expected_numbers == "$actual_numbers" ]] || { rm -f "$map" "$output" "$verify" "$expected" "$actual"; rootpxe_layout_readback_failed partition_numbers; return 1; }
    awk -v map="$map" '
      BEGIN { ok=1; while ((getline < map) > 0) { split($0,a,"\t"); starts[a[1]]=a[2]; sizes[a[1]]=a[3] } close(map) }
      /start=/ { dev=$1; n=dev; sub(/^.*[^0-9]/,"",n); split($0,a,","); st=a[1]; sub(/.*start=[[:space:]]*/,"",st); sz=a[2]; sub(/.*size=[[:space:]]*/,"",sz); if ((n in starts) && (st != starts[n] || sz != sizes[n])) ok=0 }
      END { exit(ok ? 0 : 1) }' "$verify" || { rm -f "$map" "$output" "$verify" "$expected" "$actual"; rootpxe_layout_readback_failed partition_geometry; return 1; }
    rootpxe_sfdisk_layout_fingerprint "$output" >"$expected" || { rm -f "$map" "$output" "$verify" "$expected" "$actual"; rootpxe_layout_readback_failed expected_format; return 1; }
    rootpxe_sfdisk_layout_fingerprint "$verify" >"$actual" || { rm -f "$map" "$output" "$verify" "$expected" "$actual"; rootpxe_layout_readback_failed actual_format; return 1; }
    cmp -s "$expected" "$actual" || { rm -f "$map" "$output" "$verify" "$expected" "$actual"; rootpxe_layout_readback_failed semantic_identity; return 1; }
    rm -f "$map" "$verify" "$expected" "$actual"
    # The immutable default has no adjusted partition file.  The generated
    # d1.deployment.partitions is retained only for a changed task and removed
    # by rootpxe_cleanup_task_json when the PXEOS session completes.
    [[ ${rootpxe_deployment_layout_changed:-yes} == yes ]] || rm -f "$output"
}
rootpxe_clear_smb_plaintext() { unset smb_username smb_password smb_domain; }
rootpxe_cleanup_smb_credentials() { [[ -n ${smb_credentials_file:-} ]] && rm -f -- "$smb_credentials_file"; smb_credentials_file=""; rootpxe_clear_smb_plaintext; }

# SMB credentials are decoded by the fixed checkin parser and never enter the
# kernel command line. The temporary file is removed by pxeos.mount.
rootpxe_prepare_smb_credentials() {
    smb_credentials_file=""
    if [[ ${protocol:-nfs} != "smb" ]]; then rootpxe_clear_smb_plaintext; return 0; fi
    [[ -n ${smb_username:-} && -n ${smb_password:-} ]] || { rootpxe_clear_smb_plaintext; return 1; }
    local file="/tmp/pxeos.smb.credentials.$$"
    local username="$smb_username" password="$smb_password" domain="${smb_domain:-}"
    [[ $username != *$'\n'* && $username != *$'\r'* && $password != *$'\n'* && $password != *$'\r'* && $domain != *$'\n'* && $domain != *$'\r'* ]] || { rootpxe_clear_smb_plaintext; return 1; }
    if ! ( umask 077; {
        printf 'username=%s\npassword=%s\n' "$username" "$password"
        [[ -z $domain ]] || printf 'domain=%s\n' "$domain"
    } > "$file" ); then
        rm -f "$file"
        rootpxe_clear_smb_plaintext; return 1
    fi
    chmod 600 "$file" || { rm -f "$file"; rootpxe_clear_smb_plaintext; return 1; }
    smb_credentials_file="$file"
    export smb_credentials_file
    rootpxe_clear_smb_plaintext
}

# The server owns the cancellation fence. This must run before any image
# operation because an authorized task may write a local disk.
rootpxe_request_disk_permit() {
    rootpxe_request_disk_permit_for_target "${1:-}" "${2:-capture_read_write}"
}

rootpxe_clear_disk_permit() {
    [[ -z ${rootpxe_disk_permit_bindings_file:-} ]] || rm -f -- "$rootpxe_disk_permit_bindings_file"
    unset rootpxe_disk_permit_granted rootpxe_disk_permit_target_id rootpxe_disk_permit_operation
    unset rootpxe_disk_permit_bindings_file
    rootpxe_disk_permit_http_status=""
    rootpxe_disk_permit_code=""
    rootpxe_disk_permit_console_reason=""
    rootpxe_disk_permit_report_message=""
}

# A queued task retry reaches /bin/pxeos through exec, which deliberately
# retains its environment.  The permit map is attempt-local and must not
# survive that boundary: duplicate-map rejection would otherwise block the
# same disk after the server has granted a new permit.
rootpxe_reset_disk_permit_retry_state() {
    local map_file="${rootpxe_disk_permit_disk_map_file:-}"
    if [[ -n $map_file ]]; then
        [[ $map_file == /tmp/rootpxe-disk-permit-map.* && -f $map_file && ! -L $map_file && -O $map_file ]] || return 1
        rm -f -- "$map_file" || return 1
    fi
    unset rootpxe_disk_permit_disk_map_file
    rootpxe_clear_disk_permit
}

# Only recognized server codes are rendered.  Unknown codes and response
# bodies remain private because either can contain unsafe remote text.
rootpxe_set_disk_permit_reason() {
    local body="$1" http_code="$2" code=""
    rootpxe_disk_permit_http_status="$http_code"
    if command -v jq >/dev/null 2>&1; then
        code=$(jq -er '.code | strings' <<<"$body" 2>/dev/null || :)
    fi
    rootpxe_disk_permit_console_reason="Disk permission was denied."
    rootpxe_disk_permit_report_message="Disk permission was denied. Confirm the task, target disk, and operation binding."
    case "$code" in
        DISK_PERMIT_INVALID_REQUEST)
            rootpxe_disk_permit_code="$code"
            rootpxe_disk_permit_console_reason="Disk permit request is invalid."
            rootpxe_disk_permit_report_message="Disk permit request is invalid. Check the task context and operation."
            ;;
        DISK_PERMIT_UNSUPPORTED_OPERATION)
            rootpxe_disk_permit_code="$code"
            rootpxe_disk_permit_console_reason="Disk operation is not supported."
            rootpxe_disk_permit_report_message="Disk operation is not supported. Check the task type."
            ;;
        DISK_PERMIT_INVALID_TARGET)
            rootpxe_disk_permit_code="$code"
            rootpxe_disk_permit_console_reason="Disk target identifier is invalid."
            rootpxe_disk_permit_report_message="Disk target identifier is invalid. Check the stable disk identifier."
            ;;
        DISK_PERMIT_TASK_TYPE_MISMATCH)
            rootpxe_disk_permit_code="$code"
            rootpxe_disk_permit_console_reason="Task type does not allow this disk operation."
            rootpxe_disk_permit_report_message="Task type does not allow this disk operation. Check the task configuration."
            ;;
        DISK_PERMIT_BINDING_CONFLICT)
            rootpxe_disk_permit_code="$code"
            rootpxe_disk_permit_console_reason="Disk permit binding does not match the task."
            rootpxe_disk_permit_report_message="Disk permit binding does not match the task. Confirm the target disk and operation."
            ;;
        DISK_PERMIT_TASK_NOT_FOUND)
            rootpxe_disk_permit_code="$code"
            rootpxe_disk_permit_console_reason="Task is not available for disk permission."
            rootpxe_disk_permit_report_message="Task is unavailable for disk permission. Confirm the task status."
            ;;
        DISK_PERMIT_TASK_REJECTED)
            rootpxe_disk_permit_code="$code"
            rootpxe_disk_permit_console_reason="Task or disk binding was rejected."
            rootpxe_disk_permit_report_message="Task or disk binding was rejected. Confirm the task status."
            ;;
        DISK_PERMIT_TASK_NOT_RUNNING)
            rootpxe_disk_permit_code="$code"
            rootpxe_disk_permit_console_reason="Task is not running for disk permission."
            rootpxe_disk_permit_report_message="Task is not running for disk permission. Confirm the task status."
            ;;
    esac
}

rootpxe_set_disk_permit_protocol_error() {
    rootpxe_disk_permit_http_status="$1"
    rootpxe_disk_permit_code=""
    rootpxe_disk_permit_console_reason="Disk permit response is invalid."
    rootpxe_disk_permit_report_message="Disk permit response is invalid. Check the server protocol and task binding."
}

# A permit denial alone never proves that a task was cancelled.  Ask the
# status endpoint and accept only explicit JSON terminal states.
rootpxe_task_status_confirms_disk_permit_cancellation() {
    local api="${pxeapi:-${web:-}}" response body http_code status
    [[ -n $api ]] || return 1
    response=$(rootpxe_task_curl -ks --connect-timeout 10 --max-time 30 \
        --data-urlencode "taskid=$taskid" --data-urlencode "token=$task_token" \
        --data-urlencode "mac=$mac" -w $'\n%{http_code}' "${api}task-status" 2>/dev/null) || return 1
    http_code=${response##*$'\n'}
    body=${response%$'\n'*}
    command -v jq >/dev/null 2>&1 || return 1
    status=$(jq -er '.status | strings' <<<"$body" 2>/dev/null) || return 1
    case "$http_code:$status" in
        2[0-9][0-9]:cancelled|2[0-9][0-9]:superseded|2[0-9][0-9]:deleted|404:deleted) return 0 ;;
        *) return 1 ;;
    esac
}

# Permit is bound to a stable target disk identity and the planned destructive
# operation.  A successful HTTP response alone is never sufficient.
rootpxe_request_disk_permit_for_target() {
    local target_id="$1" operation="$2" api response body http_code granted echoed_target echoed_operation capabilities
    # Return values: 0 granted; 10 confirmed cancellation; 11 retry; 12 deny/protocol.
    rootpxe_clear_disk_permit
    rootpxe_require_task_context || return 11
    api="${pxeapi:-${web:-}}"
    [[ -n $api ]] || return 11
    capabilities=$(rootpxe_deployment_identity_capabilities_json) && rootpxe_deployment_identity_capabilities_valid "$capabilities" || return 12
    response=$(rootpxe_task_curl -ks --connect-timeout 10 --max-time 30 \
        --data-urlencode "taskid=$taskid" --data-urlencode "token=$task_token" \
        --data-urlencode "mac=$mac" --data-urlencode "targetId=$target_id" \
        --data-urlencode "operation=$operation" --data-urlencode "cloudInitCapability=linux-nocloud-v5" \
        --data-urlencode 'deploymentIdentityProtocolVersions=[1]' --data-urlencode "deploymentIdentityCapabilities=$capabilities" \
        -w $'\n%{http_code}' "${api}disk-permit" 2>/dev/null) || return 11
    http_code=${response##*$'\n'}
    body=${response%$'\n'*}
    [[ $http_code =~ ^[0-9]{3}$ ]] || { rootpxe_set_disk_permit_protocol_error unknown; return 12; }
    [[ $http_code =~ ^5[0-9][0-9]$ ]] && return 11

    if [[ $http_code =~ ^2[0-9][0-9]$ ]]; then
        command -v jq >/dev/null 2>&1 || { rootpxe_set_disk_permit_protocol_error "$http_code"; return 12; }
        granted=$(jq -r 'if (.granted | type) == "boolean" then .granted else error("granted must be boolean") end' <<<"$body" 2>/dev/null) || {
            rootpxe_set_disk_permit_protocol_error "$http_code"; return 12
        }
        if [[ $granted == true ]]; then
            echoed_target=$(jq -er '.targetId | strings' <<<"$body" 2>/dev/null) || {
                rootpxe_set_disk_permit_protocol_error "$http_code"; return 12
            }
            echoed_operation=$(jq -er '.operation | strings' <<<"$body" 2>/dev/null) || {
                rootpxe_set_disk_permit_protocol_error "$http_code"; return 12
            }
            if [[ $echoed_target == "$target_id" && $echoed_operation == "$operation" ]]; then
                rootpxe_disk_permit_granted=yes
                rootpxe_disk_permit_target_id="$echoed_target"
                rootpxe_disk_permit_operation="$echoed_operation"
                export rootpxe_disk_permit_granted rootpxe_disk_permit_target_id rootpxe_disk_permit_operation
                return 0
            fi
            rootpxe_set_disk_permit_protocol_error "$http_code"
            return 12
        fi
        rootpxe_set_disk_permit_reason "$body" "$http_code"
        rootpxe_task_status_confirms_disk_permit_cancellation && return 10
        return 12
    fi

    if [[ $http_code =~ ^4[0-9][0-9]$ ]]; then
        rootpxe_set_disk_permit_reason "$body" "$http_code"
        rootpxe_task_status_confirms_disk_permit_cancellation && return 10
        return 12
    fi

    rootpxe_set_disk_permit_protocol_error "$http_code"
    return 12
}

# This path intentionally avoids handleError: its diagnostics include the
# kernel command line, which can carry task credentials in legacy boots.
rootpxe_report_disk_permit_denial() {
    local result report_message status="${rootpxe_disk_permit_http_status:-unknown}"
    printf '\n'
    rootpxe_console_message ERROR "Disk permission denied (HTTP $status)."
    [[ -z ${rootpxe_disk_permit_code:-} ]] || rootpxe_console_message INFO "Server code: $rootpxe_disk_permit_code."
    rootpxe_console_message INFO "Reason: ${rootpxe_disk_permit_console_reason:-Disk permit response is invalid.}"
    if ! rootpxe_require_task_context || [[ -z ${pxeapi:-${web:-}} ]]; then
        rootpxe_console_message WARN 'Cannot report disk permit failure. Retrying in 5s.'
        sleep 5
        return 1
    fi
    report_message="${rootpxe_disk_permit_report_message:-Disk permit response is invalid. Check the server protocol and task binding.} (HTTP ${status}"
    [[ -z ${rootpxe_disk_permit_code:-} ]] || report_message+=", ${rootpxe_disk_permit_code}"
    report_message+=')'
    if [[ ${rootpxe_capture_direct:-no} == yes || -n ${rootpxe_storage_workspace:-} ]]; then
        handleError "PXEOS_STAGE=permit CODE=PXEOS_DISK_PERMIT_DENIED $report_message"
        return 75
    fi
    if rootpxe_error_wait_for_retry "$report_message" PXEOS_DISK_PERMIT_DENIED; then
        result=0
    else
        result=$?
    fi
    [[ $result -eq 2 ]] && return 20
    [[ $result -eq 75 ]] && return 75
    rootpxe_console_message WARN 'Disk permit failure reporting did not complete. Retrying in 5s.'
    sleep 5
    return 1
}

rootpxe_wait_for_disk_permit() {
    local target_id="${1:-}" operation="${2:-capture_read_write}" result
    while :; do
        if rootpxe_request_disk_permit_for_target "$target_id" "$operation"; then
            result=0
        else
            result=$?
        fi
        case $result in
            0) return 0 ;;
            10) return 10 ;;
            12)
                if rootpxe_report_disk_permit_denial; then
                    result=0
                else
                    result=$?
                fi
                [[ $result -ne 20 && $result -ne 75 ]] || return "$result"
                ;;
            *)
                printf '%s\n' \
                    '[WARN]  Disk permission not confirmed. Retrying in 5s.' \
                    '[INFO]  SSH is available for troubleshooting.'
                sleep 5
                ;;
        esac
    done
}

# Atomically bind every disk in a multi-disk capture before any path is allowed
# to replay an XFS journal or write capture metadata.  Arguments are alternating
# stable target id and operation; the server response must be the same set.
rootpxe_request_disk_permit_batch() {
    local api response body http_code request granted expected actual binding_file capabilities
    local -a items=() ids=() ops=()
    (( $# >= 2 && $# % 2 == 0 && $# <= 128 )) || return 12
    rootpxe_require_task_context || return 11
    command -v jq >/dev/null 2>&1 || return 12
    api="${pxeapi:-${web:-}}"; [[ -n $api ]] || return 11
    capabilities=$(rootpxe_deployment_identity_capabilities_json) && rootpxe_deployment_identity_capabilities_valid "$capabilities" || return 12
    while (( $# )); do
        [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ && $2 =~ ^(capture_read_write|deploy_write|nvme_format\+deploy_write)$ ]] || return 12
        ids+=("$1"); ops+=("$2"); items+=("$(jq -cn --arg targetId "$1" --arg operation "$2" '{targetId:$targetId,operation:$operation}')")
        shift 2
    done
    [[ $(printf '%s\n' "${ids[@]}" | sort -u | wc -l) -eq ${#ids[@]} ]] || return 12
    request=$(printf '%s\n' "${items[@]}" | jq -cs .) || return 12
    response=$(rootpxe_task_curl -ks --connect-timeout 10 --max-time 30 --data-urlencode "taskid=$taskid" --data-urlencode "token=$task_token" --data-urlencode "mac=$mac" --data-urlencode "targets=$request" --data-urlencode "cloudInitCapability=linux-nocloud-v5" \
        --data-urlencode 'deploymentIdentityProtocolVersions=[1]' --data-urlencode "deploymentIdentityCapabilities=$capabilities" \
        -w $'\n%{http_code}' "${api}disk-permit" 2>/dev/null) || return 11
    http_code=${response##*$'\n'}; body=${response%$'\n'*}
    [[ $http_code =~ ^[0-9]{3}$ ]] || { rootpxe_set_disk_permit_protocol_error unknown; return 12; }
    [[ $http_code =~ ^5[0-9][0-9]$ ]] && return 11
    if [[ $http_code =~ ^2[0-9][0-9]$ ]]; then
        granted=$(jq -er 'if (.granted | type) == "boolean" then .granted else error("granted must be boolean") end' <<<"$body" 2>/dev/null) || { rootpxe_set_disk_permit_protocol_error "$http_code"; return 12; }
        if [[ $granted != true ]]; then
            rootpxe_set_disk_permit_reason "$body" "$http_code"
            rootpxe_task_status_confirms_disk_permit_cancellation && return 10
            return 12
        fi
    elif [[ $http_code =~ ^4[0-9][0-9]$ ]]; then
        rootpxe_set_disk_permit_reason "$body" "$http_code"
        rootpxe_task_status_confirms_disk_permit_cancellation && return 10
        return 12
    else
        rootpxe_set_disk_permit_protocol_error "$http_code"
        return 12
    fi
    expected=$(jq -cS 'sort_by(.targetId,.operation)' <<<"$request") || { rootpxe_set_disk_permit_protocol_error "$http_code"; return 12; }
    actual=$(jq -ceS '[.targets[] | if ((.targetId|type)=="string" and (.operation|type)=="string") then {targetId,operation} else error("target type") end] | sort_by(.targetId,.operation)' <<<"$body" 2>/dev/null) || { rootpxe_set_disk_permit_protocol_error "$http_code"; return 12; }
    [[ $actual == "$expected" ]] || { rootpxe_set_disk_permit_protocol_error "$http_code"; return 12; }
    binding_file=$(mktemp /tmp/rootpxe-disk-permits.XXXXXX) || return 12
    chmod 600 "$binding_file" || { rm -f "$binding_file"; return 12; }
    printf '%s\n' "$actual" >"$binding_file" || { rm -f "$binding_file"; return 12; }
    [[ -z ${rootpxe_disk_permit_bindings_file:-} ]] || rm -f -- "$rootpxe_disk_permit_bindings_file"
    rootpxe_disk_permit_bindings_file="$binding_file"; export rootpxe_disk_permit_bindings_file
    return 0
}

rootpxe_wait_for_disk_permit_batch() {
    local result
    while :; do
        if rootpxe_request_disk_permit_batch "$@"; then
            return 0
        else
            result=$?
        fi
        [[ $result -eq 10 ]] && return 10
        if [[ $result -eq 11 ]]; then
            printf '%s\n' '[WARN]  Disk permission not confirmed. Retrying in 5s.' '[INFO]  SSH is available for troubleshooting.'
            sleep 5
            continue
        fi
        # Batch replies intentionally disclose no per-disk detail.  Reuse the
        # existing bounded error reporter, then retry only after the service
        # has accepted the failed state.
        rootpxe_set_disk_permit_protocol_error batch
        if rootpxe_report_disk_permit_denial; then
            result=0
        else
            result=$?
        fi
        [[ $result -ne 20 && $result -ne 75 ]] || return "$result"
    done
}

rootpxe_record_disk_permit_binding() {
    local disk="$1" target_id="$2" operation="$3" map_file
    [[ $disk == /dev/* && $target_id =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ && $operation =~ ^(capture_read_write|deploy_write|nvme_format\+deploy_write)$ ]] || return 1
    if [[ -z ${rootpxe_disk_permit_disk_map_file:-} ]]; then
        map_file=$(mktemp /tmp/rootpxe-disk-permit-map.XXXXXX) || return 1
        chmod 600 "$map_file" || { rm -f "$map_file"; return 1; }
        rootpxe_disk_permit_disk_map_file="$map_file"; export rootpxe_disk_permit_disk_map_file
    fi
    [[ -r $rootpxe_disk_permit_disk_map_file ]] || return 1
    awk -F '\t' -v disk="$disk" -v target="$target_id" '($1 == disk || $2 == target) { bad=1 } END { exit bad }' "$rootpxe_disk_permit_disk_map_file" || return 1
    printf '%s\t%s\t%s\n' "$disk" "$target_id" "$operation" >>"$rootpxe_disk_permit_disk_map_file"
}

rootpxe_verify_disk_permit_binding() {
    local disk="$1" operation="$2" target_id map_disk mapped_id mapped_operation
    [[ -r ${rootpxe_disk_permit_disk_map_file:-} ]] || return 1
    IFS=$'\t' read -r map_disk mapped_id mapped_operation < <(awk -F '\t' -v disk="$disk" '
      NF != 3 || $1 !~ /^\/dev\// || $2 !~ /^[A-Za-z0-9][A-Za-z0-9._:-]*$/ || $3 !~ /^(capture_read_write|deploy_write|nvme_format\+deploy_write)$/ { bad=1 }
      seen_disk[$1]++ || seen_target[$2]++ { bad=1 }
      $1 == disk { row=$0; count++ }
      END { if (!bad && count == 1) print row; else exit 1 }
    ' "$rootpxe_disk_permit_disk_map_file") || return 1
    [[ $map_disk == "$disk" && $mapped_id =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]] || return 1
    target_id=$(rootpxe_disk_stable_identity "$disk") || return 1
    [[ $target_id == "$mapped_id" ]] || return 1
    case "$mapped_operation:$operation" in
        "$operation:$operation"|nvme_format+deploy_write:deploy_write) ;;
        *) return 1 ;;
    esac
    if [[ -r ${rootpxe_disk_permit_bindings_file:-} ]]; then
        jq -e --arg targetId "$mapped_id" --arg operation "$mapped_operation" \
            'any(.[]; .targetId == $targetId and .operation == $operation)' \
            "$rootpxe_disk_permit_bindings_file" >/dev/null 2>&1
    else
        [[ ${rootpxe_disk_permit_granted:-} == yes && ${rootpxe_disk_permit_target_id:-} == "$mapped_id" && ${rootpxe_disk_permit_operation:-} == "$mapped_operation" ]]
    fi
}

rootpxe_update_disk_permit_binding_path() {
    local old_disk="$1" new_disk="$2" target_id mapped_id mapped_operation tmp_map
    [[ -n $old_disk && -n $new_disk && $new_disk == /dev/* ]] || return 1
    [[ $old_disk != "$new_disk" ]] || return 0
    [[ -r ${rootpxe_disk_permit_disk_map_file:-} && ! -L ${rootpxe_disk_permit_disk_map_file:-} ]] || return 1
    IFS=$'\t' read -r _ mapped_id mapped_operation < <(awk -F '\t' -v disk="$old_disk" '
      NF != 3 || $1 !~ /^\/dev\// || $2 !~ /^[A-Za-z0-9][A-Za-z0-9._:-]*$/ { bad=1 }
      $1 == disk { row=$0; count++ }
      END { if (!bad && count == 1) print row; else exit 1 }
    ' "$rootpxe_disk_permit_disk_map_file") || return 1
    target_id=$(rootpxe_disk_stable_identity "$new_disk") || return 1
    [[ $target_id == "$mapped_id" ]] || return 1
    tmp_map=$(mktemp /tmp/rootpxe-disk-permit-map.XXXXXX) || return 1
    chmod 600 "$tmp_map" || { rm -f -- "$tmp_map"; return 1; }
    awk -F '\t' -v OFS='\t' -v old="$old_disk" -v next_disk="$new_disk" '{ if ($1 == old) $1 = next_disk; print }' "$rootpxe_disk_permit_disk_map_file" >"$tmp_map" || { rm -f -- "$tmp_map"; return 1; }
    mv -f -- "$tmp_map" "$rootpxe_disk_permit_disk_map_file" || { rm -f -- "$tmp_map"; return 1; }
    if [[ ${rootpxe_disk_permit_bound_disk:-} == "$old_disk" ]]; then
        rootpxe_disk_permit_bound_disk="$new_disk"
        export rootpxe_disk_permit_bound_disk
    fi
}

rootpxe_bind_granted_deploy_targets() {
    local disk target_id operation
    if [[ ${rootpxe_mpa_permit_is_batch:-no} != yes ]]; then
        disk="${hd:-}"
        target_id="${rootpxe_disk_permit_target_id:-}"
        operation="${rootpxe_disk_permit_operation:-}"
        [[ ${rootpxe_disk_permit_granted:-} == yes && $target_id == "${rootpxe_planned_target_id:-$target_id}" && $operation == "${rootpxe_planned_disk_operation:-$operation}" ]] || return 1
        if [[ -z ${rootpxe_disk_permit_disk_map_file:-} ]]; then
            rootpxe_record_disk_permit_binding "$disk" "$target_id" "$operation" || return 1
        fi
    fi
    for disk in ${disks:-${hd:-}}; do
        rootpxe_verify_disk_permit_binding "$disk" deploy_write || return 1
    done
}

rootpxe_activate_disk_permit_binding() {
    local disk="$1" operation="$2" map_disk mapped_id mapped_operation
    rootpxe_verify_disk_permit_binding "$disk" "$operation" || return 1
    IFS=$'\t' read -r map_disk mapped_id mapped_operation < <(awk -F '\t' -v disk="$disk" '$1 == disk { print; exit }' "$rootpxe_disk_permit_disk_map_file") || return 1
    [[ $map_disk == "$disk" ]] || return 1
    rootpxe_disk_permit_granted=yes
    rootpxe_disk_permit_target_id="$mapped_id"
    rootpxe_disk_permit_operation="$mapped_operation"
    export rootpxe_disk_permit_granted rootpxe_disk_permit_target_id rootpxe_disk_permit_operation
}

rootpxe_e2fsck_preflight() {
    local part="$1" output_file="$2" status
    [[ -n $part && -n $output_file ]] || return 16
    e2fsck -fp "$part" >"$output_file" 2>&1
    status=$?
    case $status in
        0)
            return 0
            ;;
        1)
            # A journal replay can legitimately return 1.  Re-run the safe
            # preen check and continue only when the filesystem is clean.
            e2fsck -fp "$part" >>"$output_file" 2>&1
            return $?
            ;;
        *)
            return "$status"
            ;;
    esac
}

# Capture overrides this no-op after the original partition table is saved.
# Keeping the hook here lets shrinkPartition record filesystems that were
# reduced and need expansion without coupling it to the upload entry point.
rootpxe_capture_note_partition_shrunk() {
    :
}

rootpxe_error_response_reason() {
    local response="$1" reason
    reason=$(jq -r 'if type == "object" and (.error | type) == "string" then .error else empty end' <<<"$response" 2>/dev/null) || return 0
    reason=$(rootpxe_redact_diagnostic "$reason") || return 0
    reason=$(printf '%s' "$reason" | LC_ALL=C tr -d '[:cntrl:]')
    rootpxe_utf8_safe_prefix "$reason" 160
}

rootpxe_failure_begin() {
    if [[ -z ${rootpxe_failure_started_at:-} ]]; then
        rootpxe_failure_started_at=$(date +%s) || return 1
        rootpxe_failure_wait_sec=${rootpxe_failure_wait_sec:-600}
        rootpxe_failure_action=${rootpxe_failure_action:-reboot}
        rootpxe_failure_deadline=$((rootpxe_failure_started_at + rootpxe_failure_wait_sec))
        printf '%s\n' "$rootpxe_failure_action" >/tmp/pxeos.failure_action || return 1
        rootpxe_console_message WARN 'Task failed. The configured failure wait has started.'
        if [[ -n ${rootpxe_deploy_control_dir:-} ]]; then
            rootpxe_console_message INFO "Failure wait: ${rootpxe_failure_wait_sec}s from first failure. PXEOS will stay available."
        else
            rootpxe_console_message INFO "Failure wait: ${rootpxe_failure_wait_sec}s from first failure. Timeout action: $rootpxe_failure_action."
        fi
    fi
    # Only the first acknowledged report can update the checkin policy. Its
    # wait still starts at the original failure, never at this response.
    if [[ -n ${1:-} && ${rootpxe_failure_policy_confirmed:-no} != yes ]]; then
        rootpxe_failure_wait_sec=$(jq -r --argjson fallback "$rootpxe_failure_wait_sec" 'if (.waitSec|type) == "number" and (.waitSec|floor) == .waitSec and .waitSec >= 60 and .waitSec <= 3600 then .waitSec else $fallback end' <<<"$1") || return 1
        rootpxe_failure_action=$(jq -r --arg fallback "$rootpxe_failure_action" 'if .failureAction == "shutdown" or .failureAction == "reboot" then .failureAction else $fallback end' <<<"$1") || return 1
        rootpxe_failure_deadline=$((rootpxe_failure_started_at + rootpxe_failure_wait_sec))
        rootpxe_failure_policy_confirmed=yes
        printf '%s\n' "$rootpxe_failure_action" >/tmp/pxeos.failure_action || return 1
    fi
}

rootpxe_failure_remaining() {
    local remaining=$((rootpxe_failure_deadline - $(date +%s)))
    (( remaining > 0 )) || return 2
    printf '%s\n' "$remaining"
}

rootpxe_error_report() {
    rootpxe_error_report_response=''
    local message code="${2:-PXEOS_ERROR}" api="${pxeapi:-${web:-}}" response='' raw_response http_status response_reason reason_line stage='' stage_count=0 stage_invalid=0 stage_match stage_remainder stage_value remaining request_timeout
    local -a error_args
    rootpxe_require_task_context || return 1
    [[ -n $api ]] || return 1
    rootpxe_failure_begin || return 1
    if [[ ${rootpxe_failure_inventory_sent:-no} != yes ]]; then
        rootpxe_failure_inventory_sent=yes
        rootpxe_send_hardware_inventory || true
    fi
    message=$(rootpxe_bound_callback_message "$1") || return 1
    # Only resume-safe stages may be persisted independently of the diagnostic
    # message. A malformed, repeated, or arbitrary marker is intentionally not
    # sent, so the service cannot resume a disk-writing phase by inference.
    stage_remainder="$message"
    while [[ $stage_remainder =~ (^|[[:space:]])PXEOS_STAGE=([^[:space:]]+) ]]; do
        stage_match="${BASH_REMATCH[0]}"
        stage_value="${BASH_REMATCH[2]}"
        case $stage_value in
            customizing_hostname|cloud_init)
                stage_count=$((stage_count + 1))
                stage="$stage_value"
                ;;
            *) stage_invalid=1 ;;
        esac
        stage_remainder=${stage_remainder#*"$stage_match"}
    done
    error_args=(
        --data-urlencode "taskid=$taskid" --data-urlencode "token=$task_token"
        --data-urlencode "mac=$mac" --data-urlencode "errorCode=$code"
        --data-urlencode "message=$message"
    )
    [[ $stage_count -eq 1 && $stage_invalid -eq 0 ]] && error_args+=(--data-urlencode "stage=$stage")
    while :; do
        remaining=$(rootpxe_failure_remaining) || return 2
        request_timeout=$(( remaining < 30 ? remaining : 30 ))
        if ! raw_response=$(rootpxe_task_curl -ks --connect-timeout "$(( remaining < 10 ? remaining : 10 ))" --max-time "$request_timeout" -w '\n%{http_code}' \
            "${error_args[@]}" "${api}error" 2>/dev/null); then
            printf '%s\n' \
                "[WARN]  Error report failed. Retrying in 5s." \
                "[INFO]  SSH is available for troubleshooting."
            remaining=$(rootpxe_failure_remaining) || return 2
            sleep "$(( remaining < 5 ? remaining : 5 ))"
            continue
        fi
        http_status=${raw_response##*$'\n'}
        response=${raw_response%$'\n'*}
        [[ $http_status =~ ^[0-9]{3}$ ]] || { http_status=000; response=$raw_response; }
        if [[ $http_status =~ ^2 ]] && jq -e 'type == "object" and .accepted == true' >/dev/null 2>&1 <<<"$response"; then
            rootpxe_failure_begin "$response" || return 1
            if [[ ${rootpxe_capture_direct:-no} == yes && ${rootpxe_capture_stopped:-no} == yes ]]; then rootpxe_capture_released=yes; fi
            break
        fi
        response_reason=$(rootpxe_error_response_reason "$response")
        if [[ $http_status == 4[0-9][0-9] && $http_status != 408 && $http_status != 429 ]]; then
            rootpxe_failure_report_rejected=yes
            rootpxe_console_message ERROR "Error report rejected (HTTP $http_status). Stopping task."
            while [[ -n $response_reason ]]; do
                reason_line=$(rootpxe_utf8_safe_prefix "$response_reason" 72)
                rootpxe_console_message ERROR "$reason_line"
                response_reason=${response_reason#"$reason_line"}
            done
            return 1
        fi
        if [[ -n $response_reason ]]; then
            printf '%s\n' \
                "[WARN]  Error report rejected (HTTP $http_status): $response_reason. Retrying in 5s." \
                "[INFO]  SSH is available for troubleshooting."
        else
            printf '%s\n' \
                "[WARN]  Error report not confirmed (HTTP $http_status). Retrying in 5s." \
                "[INFO]  SSH is available for troubleshooting."
        fi
        response=''
        remaining=$(rootpxe_failure_remaining) || return 2
        sleep "$(( remaining < 5 ? remaining : 5 ))"
    done
    rootpxe_error_report_response=$response
}

rootpxe_error_wait_for_retry() {
    # exec below does not run EXIT traps; stop the old sampler before any
    # error reporting, polling or admission of an administrator retry.
    killStatusReporter
    local response=${4:-} status remaining request_timeout report_confirmed=no api="${pxeapi:-${web:-}}" timeout_message
    rootpxe_failure_begin || return 1
    if [[ ${3:-} != console_shown ]]; then
        rootpxe_task_console_failure ERROR "$1"
    fi
    rootpxe_require_task_context || return 1
    [[ -n $api ]] || return 1
    if ! jq -e 'type == "object" and .accepted == true' >/dev/null 2>&1 <<<"$response" && [[ ${rootpxe_failure_report_rejected:-no} != yes ]]; then
        rootpxe_error_report "$1" "${2:-PXEOS_ERROR}" || true
        response=$rootpxe_error_report_response
    fi
    if jq -e 'type == "object" and .accepted == true' >/dev/null 2>&1 <<<"$response"; then
        rootpxe_failure_begin "$response" || return 1
        report_confirmed=yes
    fi
    timeout_message="Timeout action: $rootpxe_failure_action."
    [[ -z ${rootpxe_deploy_control_dir:-} ]] || timeout_message='PXEOS remains available for retry.'
    if [[ $report_confirmed == yes ]]; then
        rootpxe_console_message ERROR 'Error reported to RootPXE.'
    else
        rootpxe_console_message WARN "Error report is not confirmed. $timeout_message"
    fi
    rootpxe_console_message INFO 'SSH is available for troubleshooting.'
    if [[ -n ${rootpxe_deploy_control_dir:-} ]]; then
        if [[ $report_confirmed == yes ]] &&
            [[ -z ${rootpxe_storage_workspace:-} || ( ${rootpxe_storage_released:-no} == yes && ${rootpxe_storage_stopped:-no} == yes && -z ${rootpxe_storage_pid:-} ) ]] &&
            jq -e '.status == "failed" and (.waitSec | type) == "number" and (.waitSec | floor) == .waitSec and .waitSec >= 60 and .waitSec <= 3600 and (.failureAction == "reboot" or .failureAction == "shutdown")' >/dev/null 2>&1 <<<"$response"; then
            printf '%s\n' "$rootpxe_failure_deadline" "$rootpxe_failure_action" >"$rootpxe_deploy_control_dir/failure-policy" || return 1
            rootpxe_console_message INFO "Failure wait: ${rootpxe_failure_wait_sec}s from first failure. Timeout action: $rootpxe_failure_action."
        fi
        rootpxe_console_message INFO 'Select Retry in the web UI to start the deployment again.'
        return 2
    elif [[ $report_confirmed == yes && ( -z ${rootpxe_storage_workspace:-} || ( ${rootpxe_storage_released:-no} == yes && ${rootpxe_storage_stopped:-no} == yes && -z ${rootpxe_storage_pid:-} ) ) ]]; then
        rootpxe_console_message INFO 'Select Retry in the web UI to resume.'
    else
        rootpxe_console_message WARN 'Retry is unavailable until error reporting and storage cleanup are confirmed.'
        rootpxe_console_message INFO "Any remote protection remains held. $timeout_message"
    fi
    rootpxe_console_message INFO "Timeout: ${rootpxe_failure_wait_sec}s from first failure. $timeout_message"
    local status_result http_status
    while :; do
        remaining=$(rootpxe_failure_remaining) || remaining=0
        status=''
        if [[ $report_confirmed == yes ]]; then
            request_timeout=$(( remaining == 0 ? 5 : remaining < 20 ? remaining : 20 ))
            status_result=$(rootpxe_task_curl -ks --connect-timeout "$(( request_timeout < 10 ? request_timeout : 10 ))" --max-time "$request_timeout" \
                --data-urlencode "taskid=$taskid" --data-urlencode "token=$task_token" \
                --data-urlencode "mac=$mac" -w '\n%{http_code}' "${api}task-status" 2>/dev/null) || status_result=''
            http_status=${status_result##*$'\n'}
            case $http_status in
                200) status=$(jq -er 'if type == "object" and (.status | type) == "string" then .status else empty end' <<<"${status_result%$'\n'*}" 2>/dev/null) || status='' ;;
                400|401|403|404|409) return 75 ;;
            esac
        fi
        if [[ $status == queued && -z ${rootpxe_deploy_control_dir:-} ]]; then
            if [[ -z ${rootpxe_storage_workspace:-} || ( ${rootpxe_storage_released:-no} == yes && ${rootpxe_storage_stopped:-no} == yes && -z ${rootpxe_storage_pid:-} ) ]]; then
                rootpxe_console_message INFO 'Retry requested. Resuming task.'
                rootpxe_storage_reset_retry_state || return 75
                rootpxe_reset_disk_permit_retry_state || return 75
                rootpxe_task_log_release_pin || true
                unset rootpxe_failure_started_at rootpxe_failure_deadline rootpxe_failure_policy_confirmed rootpxe_failure_report_rejected rootpxe_failure_inventory_sent
                exec /bin/pxeos
            fi
        fi
        if [[ $status == deleted || $status == cancelled || $status == superseded || $status == running || $status == completed ]]; then
            rootpxe_console_message INFO 'The failed task changed. Its timeout action was cancelled.'
            return 75
        fi
        if (( remaining == 0 )); then
            rootpxe_console_message WARN "Wait timed out. $timeout_message"
            # An old attempt must not power off a new one, even when the
            # retry arrives exactly at the end of the wait.
            if [[ $status == failed || $status == attention ]]; then return 2; fi
            return 75
        fi
        if remaining=$(rootpxe_failure_remaining); then
            sleep "$(( remaining < 5 ? remaining : 5 ))"
        fi
    done
}

rootpxe_directory_size_bytes() {
    local root="$1"
    local total=0 bytes sizes
    sizes=$(find "$root" -type f ! -name '.rootpxe-capture-taskid' -exec stat -c %s {} +) || return 1
    [[ -z $sizes ]] && { echo 0; return 0; }
    while IFS= read -r bytes; do
        [[ $bytes =~ ^[0-9]+$ ]] || return 1
        total=$((total + bytes))
    done <<< "$sizes"
    echo "$total"
}

# RootPXE 任务阶段上报：缺少任务上下文失败；无 web/pxeapi 时跳过。
rootpxe_stage() {
    local st="$1"
    local msg="${2:-}"
    if declare -F rootpxe_message_text >/dev/null 2>&1; then
        msg=$(rootpxe_message_text "$msg")
    fi
    rootpxe_require_task_context || return 1
    local api="${pxeapi:-${web:-}}"
    [[ -z $api ]] && return 0
    rootpxe_task_curl -ks --max-time 20 \
        --data-urlencode "taskid=$taskid" \
        --data-urlencode "token=$task_token" \
        --data-urlencode "mac=$mac" \
        --data-urlencode "stage=$st" \
        --data-urlencode "status=running" \
        --data-urlencode "message=$msg" \
        "${api}stage" >/dev/null 2>&1 || true
}

# NVMe sector-size alignment is deliberately fail-closed.  The server must
# inject these values only after its disk-permit decision; they must never be
# logged or accepted from an unauthenticated source:
#   rootpxe_disk_permit_granted=yes
#   rootpxe_disk_permit_target_id=<ID_WWN or ID_SERIAL>
#   rootpxe_disk_permit_operation=nvme_format+deploy_write
rootpxe_target_use_fail() {
    rootpxe_target_use_code="$1"
    rootpxe_target_use_reason="$2"
    return 1
}

rootpxe_target_stat_device_id() {
    local value="$1" major minor
    [[ $value =~ ^block\ special\ file\|([0-9a-fA-F]{1,8}):([0-9a-fA-F]{1,8})$ ]] || return 1
    major=${BASH_REMATCH[1]}; minor=${BASH_REMATCH[2]}
    printf '%s:%s\n' "$((16#$major))" "$((16#$minor))"
}

# A read-only snapshot, not a reservation: repeat immediately before writers.
# Match device numbers rather than paths so mounted DM/LVM descendants count.
# Active but unmounted LVs and read-only diagnostic block FDs are permitted.
rootpxe_target_disk_use_preflight() {
    local -x LC_ALL=C
    local disk="$1" tool canonical info device_id graph ids state swap_path swap_type swap_info swap_id
    local fd_dir fd fd_info fd_id flags mode
    rootpxe_target_use_code=""; rootpxe_target_use_reason=""
    for tool in lsblk jq stat readlink awk; do
        command -v "$tool" >/dev/null 2>&1 || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE required_tool_missing; return 1; }
    done
    canonical=$(readlink -f -- "$disk" 2>/dev/null) || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE target_path_unavailable; return 1; }
    [[ $canonical == /dev/* && $canonical != *[[:space:]]* ]] || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE target_path_invalid; return 1; }
    info=$(stat -L -c '%F|%t:%T' -- "$canonical" 2>/dev/null) || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE target_stat_failed; return 1; }
    device_id=$(rootpxe_target_stat_device_id "$info") || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE target_not_block_device; return 1; }
    graph=$(lsblk -J -p -o NAME,TYPE,MAJ:MIN -- "$canonical" 2>/dev/null) || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE device_graph_failed; return 1; }
    ids=$(jq -er --arg target "$canonical" --arg id "$device_id" '
        def valid: type == "object" and (.name | type == "string" and startswith("/dev/"))
            and (.type | type == "string" and length > 0)
            and (."maj:min" | type == "string" and test("^[0-9]+:[0-9]+$"))
            and ((has("children") | not) or (.children | type == "array" and all(.[]; valid)));
        if type == "object" and (.blockdevices | type == "array" and length == 1)
            and (.blockdevices[0] | valid) and .blockdevices[0]."maj:min" == $id
        then .blockdevices[0] | recurse(.children[]?) | ."maj:min"
        else error("invalid device graph") end' <<<"$graph" 2>/dev/null) || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE device_graph_invalid; return 1; }
    [[ -n $ids && -r /proc/self/mountinfo ]] || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE mount_state_unreadable; return 1; }
    state=$(awk -v ids="$ids" '
        BEGIN { n=split(ids,a,"\n"); for(i=1;i<=n;i++) selected[a[i]]=1 }
        { count++; separator=0; for(i=7;i<=NF;i++) if($i=="-") {separator=i;break}
          if(NF<10 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+:[0-9]+$/ || !separator || NF<separator+3) bad=1
          if($3 in selected) used=1 }
        END { if(bad || !count) exit 2; if(used) print "mounted"; else print "unused" }
        ' /proc/self/mountinfo 2>/dev/null) || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE mount_state_invalid; return 1; }
    [[ $state == unused ]] || { rootpxe_target_use_fail TARGET_DISK_IN_USE mounted; return 1; }
    if [[ ! -e /proc/swaps && ! -L /proc/swaps ]]; then
        # With CONFIG_SWAP disabled the kernel has no /proc/swaps entry.
        # Only a complete, CRC-checked read of this running kernel's config
        # may prove that; never fall back for an existing unreadable entry.
        command -v zcat >/dev/null 2>&1 && [[ -r /proc/config.gz ]] || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE swap_capability_unavailable; return 1; }
        state=$(zcat /proc/config.gz 2>/dev/null) || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE swap_capability_read_failed; return 1; }
        awk '/^# CONFIG_SWAP is not set$/ {disabled++} /^CONFIG_SWAP=/ {assigned++}
            END {exit !(disabled==1 && assigned==0)}' <<<"$state" || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE swap_capability_not_proven; return 1; }
        state=""
    else
        [[ -r /proc/swaps ]] || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE swap_state_unreadable; return 1; }
        state=$(awk 'NR==1 { if(NF!=5 || $1!="Filename" || $2!="Type" || $3!="Size" || $4!="Used" || $5!="Priority") exit 2; next }
            { if(NF!=5 || ($2!="partition" && $2!="file") || $3!~/^[0-9]+$/ || $4!~/^[0-9]+$/ || $5!~/^-?[0-9]+$/) exit 2; print $1 "|" $2 }
            END { if(NR==0) exit 2 }' /proc/swaps 2>/dev/null) || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE swap_state_invalid; return 1; }
    fi
    while IFS='|' read -r swap_path swap_type; do
        [[ -n $swap_path ]] || continue
        swap_info=$(stat -L -c '%F|%t:%T' -- "$swap_path" 2>/dev/null) || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE swap_device_unavailable; return 1; }
        if [[ $swap_type == partition ]]; then
            swap_id=$(rootpxe_target_stat_device_id "$swap_info") || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE swap_device_invalid; return 1; }
            if [[ $'\n'$ids$'\n' == *$'\n'"$swap_id"$'\n'* ]]; then
                rootpxe_target_use_fail TARGET_DISK_IN_USE active_swap; return 1
            fi
        fi
    done <<<"$state"
    for fd_dir in /proc/[0-9]*/fd; do
        [[ -d $fd_dir ]] || continue
        [[ -r $fd_dir && -x $fd_dir ]] || { [[ ! -d $fd_dir ]] && continue; rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE block_fd_directory_unreadable; return 1; }
        for fd in "$fd_dir"/*; do
            [[ -L $fd ]] || continue
            if ! fd_info=$(stat -L -c '%F|%t:%T' -- "$fd" 2>/dev/null); then
                [[ ! -L $fd ]] && continue
                rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE block_fd_stat_failed; return 1
            fi
            [[ $fd_info == 'block special file|'* ]] || continue
            fd_id=$(rootpxe_target_stat_device_id "$fd_info") || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE block_fd_device_invalid; return 1; }
            [[ $'\n'$ids$'\n' == *$'\n'"$fd_id"$'\n'* ]] || continue
            if ! flags=$(awk '$1=="flags:" { if(NF!=2 || $2!~/^[0-7]+$/) exit 2; value=$2; count++ }
                END { if(count!=1) exit 2; print value }' "${fd_dir%/fd}/fdinfo/${fd##*/}" 2>/dev/null); then
                [[ ! -L $fd ]] && continue
                rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE block_fd_flags_unavailable; return 1
            fi
            # FD numbers can be closed/reused while fdinfo is read.  Recheck
            # the current object before interpreting its access-mode flags.
            [[ -L $fd ]] || continue
            if ! fd_info=$(stat -L -c '%F|%t:%T' -- "$fd" 2>/dev/null); then
                [[ ! -L $fd ]] && continue
                rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE block_fd_recheck_failed; return 1
            fi
            [[ $fd_info =~ ^[^\|]+\|[0-9a-fA-F]{1,8}:[0-9a-fA-F]{1,8}$ ]] || {
                rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE block_fd_recheck_invalid; return 1
            }
            [[ $fd_info == 'block special file|'* ]] || continue
            fd_id=$(rootpxe_target_stat_device_id "$fd_info") || { rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE block_fd_device_invalid; return 1; }
            [[ $'\n'$ids$'\n' == *$'\n'"$fd_id"$'\n'* ]] || continue
            # The low octal digit contains O_ACCMODE; no large-flag overflow.
            mode=$(( ${flags: -1} & 3 ))
            case $mode in
                0) ;;
                1|2) rootpxe_target_use_fail TARGET_DISK_IN_USE writable_block_fd; return 1 ;;
                *) rootpxe_target_use_fail TARGET_DISK_STATE_UNAVAILABLE block_fd_flags_invalid; return 1 ;;
            esac
        done
    done
    return 0
}

rootpxe_target_use_reason_is_transient() {
    case "${1:-}" in
        writable_block_fd|block_fd_stat_failed|block_fd_flags_unavailable|block_fd_recheck_failed|device_graph_failed|target_stat_failed|target_path_unavailable)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

rootpxe_require_unused_target_disks() {
    local target attempt max_attempts retry_delay
    max_attempts=${ROOTPXE_TARGET_USE_MAX_ATTEMPTS:-5}
    [[ $max_attempts =~ ^[1-9][0-9]*$ ]] || max_attempts=5
    retry_delay=${ROOTPXE_TARGET_USE_RETRY_DELAY:-1}
    [[ $retry_delay =~ ^[0-9]+$ ]] || retry_delay=1
    (( $# > 0 )) || { handleError "PXEOS_STAGE=target_use CODE=TARGET_DISK_STATE_UNAVAILABLE REASON=target_set_empty"; return 1; }
    for target in "$@"; do
        for ((attempt = 1; attempt <= max_attempts; attempt++)); do
            if rootpxe_target_disk_use_preflight "$target"; then
                break
            fi
            if (( attempt < max_attempts )) && rootpxe_target_use_reason_is_transient "${rootpxe_target_use_reason:-}"; then
                if command -v udevadm >/dev/null 2>&1; then
                    udevadm settle --timeout=5 >/dev/null 2>&1 || true
                fi
                (( retry_delay > 0 )) && sleep "$retry_delay"
                continue
            fi
            handleError "PXEOS_STAGE=target_use CODE=$rootpxe_target_use_code TARGET=$target REASON=$rootpxe_target_use_reason"
            return 1
        done
    done
}

rootpxe_disk_stable_identity() {
    local LC_ALL=C
    local disk="$1" properties line="" property hash
    property=$(udevadm info --query=property --name="$disk" 2>/dev/null) || return 1
    properties="$property"
    property=""
    while IFS= read -r line || [[ -n $line ]]; do
        case $line in
            ID_WWN=*|ID_SERIAL=*)
                property="${line#*=}"
                [[ $property == *[^[:space:]]* ]] && break
                property=""
                ;;
        esac
    done <<<"$properties"
    [[ -n $property ]] || return 1
    if [[ $property =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ && $property != sha256:* ]]; then
        printf '%s\n' "$property"
        return 0
    fi
    hash=$(printf '%s' "$property" | sha256sum 2>/dev/null) || return 1
    hash=${hash%%[[:space:]]*}
    [[ $hash =~ ^[0-9a-f]{64}$ ]] || return 1
    printf 'sha256:%s\n' "$hash"
}

rootpxe_nvme_permit_matches() {
    local stable_id="$1"
    [[ ${rootpxe_disk_permit_granted:-} == yes ]] || return 1
    [[ ${rootpxe_disk_permit_target_id:-} == "$stable_id" ]] || return 1
    [[ ${rootpxe_disk_permit_operation:-} == nvme_format+deploy_write ]] || return 1
}

rootpxe_nvme_find_metadata_free_lbaf() {
    local disk="$1" wanted_sector_size="$2"
    nvme id-ns "$disk" 2>/dev/null | awk -v wanted="$wanted_sector_size" '
        match($0, /lbaf[[:space:]]+([0-9]+)[[:space:]]*:[[:space:]]*ms:([0-9]+)[[:space:]]+lbads:([0-9]+)/, fields) {
            bytes = 1
            for (i = 0; i < fields[3]; i++) bytes *= 2
            if (fields[2] == 0 && bytes == wanted) { print fields[1]; exit }
        }'
}

rootpxe_nvme_wait_for_cancel() {
    local seconds="${PXEOS_NVME_FORMAT_COUNTDOWN_SEC:-60}" reply="" started=$SECONDS tick_started
    [[ $seconds =~ ^[0-9]+$ && $seconds -le 60 ]] || seconds=60
    rootpxe_console_message WARN "NVMe logical-sector alignment will erase the namespace in ${seconds}s; press c to cancel."
    while (( SECONDS - started < seconds )); do
        tick_started=$SECONDS
        if read -r -t 1 -n 1 reply; then
            case $reply in
                [Cc]) rootpxe_stage nvme_format_cancelled 'code=NVME_FORMAT_CANCELLED reason=operator_cancelled' || true ; return 1 ;;
            esac
        fi
        # EOF 与快速非取消输入不能消耗尚未实际经过的一秒。
        if (( SECONDS == tick_started )); then sleep 1 || return 1; fi
    done
    return 0
}

rootpxe_nvme_wait_for_reenumeration() {
    local expected_id="$1" wanted_sector_size="$2" disk candidate actual_id actual_sector
    local timeout="${PXEOS_NVME_REENUM_TIMEOUT_SEC:-30}" elapsed=0
    [[ $timeout =~ ^[0-9]+$ && $timeout -le 120 ]] || timeout=30
    udevadm settle --timeout="$timeout" >/dev/null 2>&1 || true
    while (( elapsed <= timeout )); do
        for candidate in ${PXEOS_NVME_REENUM_DEVICE:-/dev/nvme*n*}; do
            [[ -b $candidate || -n ${PXEOS_NVME_REENUM_DEVICE:-} ]] || continue
            actual_id=$(rootpxe_disk_stable_identity "$candidate") || continue
            [[ $actual_id == "$expected_id" ]] || continue
            actual_sector=$(blockdev --getss "$candidate" 2>/dev/null) || continue
            [[ $actual_sector == "$wanted_sector_size" ]] || return 2
            rootpxe_nvme_reformatted_disk="$candidate"
            return 0
        done
        if (( elapsed == timeout )); then
            break
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

rootpxe_nvme_format_scope_safe() {
    local LC_ALL=C disk="$1" controller fna
    rootpxe_nvme_format_scope_reason=""
    rootpxe_nvme_format_scope_code=""
    controller=$(nvme id-ctrl "$disk" -o json 2>/dev/null) &&
        fna=$(jq -er '.fna | if type == "number" and . >= 0 and . <= 255 and floor == . then . else error("invalid FNA") end' <<<"$controller" 2>/dev/null) || {
            rootpxe_nvme_format_scope_reason=format_scope_unavailable
            rootpxe_nvme_format_scope_code=NVME_FORMAT_SCOPE_UNAVAILABLE
            return 1
        }
    [[ $fna =~ ^[0-9]+$ && $((fna & 1)) == 0 ]] || {
        rootpxe_nvme_format_scope_reason=format_scope_unsafe
        rootpxe_nvme_format_scope_code=NVME_FORMAT_SCOPE_UNSAFE
        return 1
    }
    return 0
}

rootpxe_nvme_reformat_to_sector_size() {
    local disk="$1" wanted_sector_size="$2" expected_id="$3" stable_id lbaf wait_result source_sector
    [[ $(basename "$disk") =~ ^nvme[0-9]+n[0-9]+$ ]] || return 1
    [[ $wanted_sector_size =~ ^[0-9]+$ && $wanted_sector_size -gt 0 ]] || return 1
    stable_id=$(rootpxe_disk_stable_identity "$disk") || return 1
    [[ $stable_id == "$expected_id" ]] || return 1
    rootpxe_nvme_permit_matches "$stable_id" || return 1
    lbaf=$(rootpxe_nvme_find_metadata_free_lbaf "$disk" "$wanted_sector_size")
    [[ $lbaf =~ ^[0-9]+$ ]] || return 1
    rootpxe_require_unused_target_disks "$disk" || return 1
    rootpxe_nvme_wait_for_cancel || return 1
    rootpxe_require_unused_target_disks "$disk" || return 1
    [[ $(rootpxe_disk_stable_identity "$disk") == "$stable_id" ]] || return 1
    rootpxe_nvme_format_scope_safe "$disk" || return 1
    source_sector=$(blockdev --getss "$disk" 2>/dev/null) || return 1
    rootpxe_stage nvme_formatting "code=NVME_FORMAT_STARTED source_sector=$source_sector target_sector=$wanted_sector_size target_id=$stable_id lbaf=$lbaf" || true
    # From this command onward a disk operation has started and safe abort is no longer possible.
    nvme format "$disk" --lbaf="$lbaf" --force >/dev/null 2>&1 || {
        rootpxe_stage nvme_format_failed "code=NVME_FORMAT_FAILED reason=format_command_failed source_sector=$source_sector target_sector=$wanted_sector_size target_id=$stable_id lbaf=$lbaf" || true
        return 1
    }
    rootpxe_nvme_wait_for_reenumeration "$stable_id" "$wanted_sector_size"
    wait_result=$?
    case $wait_result in
        0) rootpxe_stage nvme_format_complete "code=NVME_FORMAT_COMPLETE source_sector=$source_sector target_sector=$wanted_sector_size target_id=$stable_id lbaf=$lbaf" || true ; return 0 ;;
        2) rootpxe_stage nvme_format_failed "code=NVME_FORMAT_VERIFY_FAILED reason=logical_sector_mismatch source_sector=$source_sector target_sector=$wanted_sector_size target_id=$stable_id lbaf=$lbaf" || true ; return 1 ;;
        *) rootpxe_stage nvme_format_failed "code=NVME_FORMAT_REENUM_FAILED reason=device_not_reidentified source_sector=$source_sector target_sector=$wanted_sector_size target_id=$stable_id lbaf=$lbaf" || true ; return 1 ;;
    esac
}

rootpxe_plan_deploy_disk_operation() {
    local disk="$1" partition_file="$2" image_sector target_sector target_id candidate_lbaf
    rootpxe_nvme_format_scope_reason=""; rootpxe_nvme_format_scope_code=""
    target_id=$(rootpxe_disk_stable_identity "$disk") || return 1
    rootpxe_planned_disk_operation=deploy_write
    if [[ -r $partition_file ]]; then
        image_sector=$(awk '/^sector-size:/{print $2; exit}' "$partition_file")
        target_sector=$(blockdev --getss "$disk" 2>/dev/null) || return 1
        if [[ -n $image_sector && $image_sector != "$target_sector" ]]; then
            # Never wait for permit while a sector mismatch is already known
            # to be impossible to resolve.  NVMe must expose a matching
            # metadata-free LBAF before its destructive permit is requested.
            [[ $(basename "$disk") =~ ^nvme[0-9]+n[0-9]+$ ]] || return 1
            candidate_lbaf=$(rootpxe_nvme_find_metadata_free_lbaf "$disk" "$image_sector")
            [[ $candidate_lbaf =~ ^[0-9]+$ ]] || return 1
            rootpxe_nvme_format_scope_safe "$disk" || return 1
            rootpxe_planned_disk_operation=nvme_format+deploy_write
        fi
    fi
    rootpxe_planned_target_id="$target_id"
    export rootpxe_planned_disk_operation rootpxe_planned_target_id
}

# Build the exact ordered permit set for an mpa deployment.  The image facts
# are authoritative for disk number and bytes; getHardDisk has already used
# those bytes to choose $disks in the same order.  This function performs no
# write and may therefore run before the atomic permit request.
rootpxe_plan_mpa_disk_permits() {
    local image_path="$1" facts number bytes disk index=0 planned_id planned_operation
    local -a image_numbers=() image_bytes=() target_disks=() target_ids=() target_operations=()
    [[ ${imgType:-} == mpa && ${type:-} == down && -n ${disks:-} ]] || return 1
    facts=$(rootpxe_fixed_restore_disk_facts "$image_path") || return 1
    while IFS='|' read -r number bytes; do
        [[ $number =~ ^[1-9][0-9]*$ && $bytes =~ ^[1-9][0-9]*$ && -s $image_path/d${number}.partitions && -s $image_path/d${number}.mbr ]] || return 1
        image_numbers+=("$number"); image_bytes+=("$bytes")
    done <<<"$facts"
    for disk in $disks; do target_disks+=("$disk"); done
    (( ${#image_numbers[@]} == ${#target_disks[@]} && ${#image_numbers[@]} > 0 )) || return 1
    for index in "${!target_disks[@]}"; do
        disk=${target_disks[$index]}
        [[ $(blockdev --getsize64 "$disk" 2>/dev/null) == "${image_bytes[$index]}" ]] || return 1
        rootpxe_plan_deploy_disk_operation "$disk" "$image_path/d${image_numbers[$index]}.partitions" || return 1
        planned_id=$rootpxe_planned_target_id; planned_operation=$rootpxe_planned_disk_operation
        target_ids+=("$planned_id"); target_operations+=("$planned_operation")
    done
    rootpxe_mpa_permit_args=()
    if (( ${#target_disks[@]} == 1 )); then
        rootpxe_mpa_permit_is_batch=no
        rootpxe_planned_target_id=${target_ids[0]}
        rootpxe_planned_disk_operation=${target_operations[0]}
        export rootpxe_mpa_permit_is_batch rootpxe_planned_target_id rootpxe_planned_disk_operation
        return 0
    fi
    [[ -z ${rootpxe_disk_permit_disk_map_file:-} ]] || rm -f -- "$rootpxe_disk_permit_disk_map_file"
    unset rootpxe_disk_permit_disk_map_file
    rootpxe_clear_disk_permit
    for index in "${!target_disks[@]}"; do
        rootpxe_record_disk_permit_binding "${target_disks[$index]}" "${target_ids[$index]}" "${target_operations[$index]}" || return 1
        rootpxe_mpa_permit_args+=("${target_ids[$index]}" "${target_operations[$index]}")
    done
    rootpxe_mpa_permit_is_batch=yes
    export rootpxe_mpa_permit_is_batch
    return 0
}

# Validate before clearPartitionTables or any other write.  On a matching NVMe
# LBA format, the externally authorised reformat path may make the disk safe.
validateImageSectorSize() {
    local disk="$1" partition_file="$2" image_sector target_sector
    [[ -r $partition_file ]] || return 0
    image_sector=$(awk '/^sector-size:/{print $2; exit}' "$partition_file")
    [[ -z $image_sector ]] && return 0
    target_sector=$(blockdev --getss "$disk" 2>/dev/null) || handleError "PXEOS_STAGE=sector_validation CODE=TARGET_SECTOR_QUERY_FAILED REASON=unable_to_read_target_sector"
    [[ $image_sector == "$target_sector" ]] && return 0
    rootpxe_nvme_reformat_to_sector_size "$disk" "$image_sector" "${rootpxe_disk_permit_target_id:-}" && return 0
    [[ -z ${rootpxe_nvme_format_scope_code:-} ]] || {
        handleError "PXEOS_STAGE=sector_validation CODE=$rootpxe_nvme_format_scope_code REASON=$rootpxe_nvme_format_scope_reason"
        return 1
    }
    handleError "PXEOS_STAGE=sector_validation CODE=LOGICAL_SECTOR_MISMATCH REASON=image_${image_sector}_target_${target_sector}"
}
# Below Are non parameterized functions
# These functions will run without any arguments
#
# Clears thes creen unless its a debug task
clearScreen() {
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            clear
            ;;
    esac
}
# Displays the nice banner along with the running version
displayBanner() {
    local api_response server_version image_version="${initversion:-unavailable}"
    # health 的 version 是 API 协议号；serverVersion 是服务端软件版本。
    api_response=$(curl -Lks --connect-timeout 3 --max-time 5 "${pxeapi:-${web:-}}health" 2>/dev/null) || api_response=''
    server_version=$(jq -r 'if (.serverVersion | type) == "string" then .serverVersion else "" end' <<<"$api_response" 2>/dev/null) || server_version=''
    [[ ${#server_version} -le 64 && $server_version =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || server_version=unavailable
    if [[ $image_version != unbuilt ]] && ! [[ ${#image_version} -le 64 && $image_version =~ ^(Release|Beta|Local)-[0-9]{2}(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])-([01][0-9]|2[0-3])[0-5][0-9](-[0-9]+-[0-9]+)?$ ]]; then
        image_version=unavailable
    fi

    cat << 'EOF'
   ========================================================
   ===                                                  ===
   ===  ██████╗  ██╗  ██╗ ███████╗  ██████╗  ███████╗   ===
   ===  ██╔══██╗ ╚██╗██╔╝ ██╔════╝ ██╔═══██╗ ██╔════╝   ===
   ===  ██████╔╝  ╚███╔╝  █████╗   ██║   ██║ ███████╗   ===
   ===  ██╔═══╝   ██╔██╗  ██╔══╝   ██║   ██║ ╚════██║   ===
   ===  ██║      ██╔╝ ██╗ ███████╗ ╚██████╔╝ ███████║   ===
   ===  ╚═╝      ╚═╝  ╚═╝ ╚══════╝  ╚═════╝  ╚══════╝   ===
   ===                                                  ===
   ==================== PXEOS Runtime =====================
   ========================================================
EOF

    rootpxe_console_message INFO "PXEOS version: $image_version"
    rootpxe_console_message INFO "RootPXE version: $server_version"
    printf '\n'
}
# Gets all system mac addresses except for loopback
#getMACAddresses() {
#    read ifaces <<< $(/usr/sbin/lshw -c network -json | jq -s '.[] | .logicalname' | tr -d '"' | tr '[:space:]' '|' | sed 's/[|]$//g')
#    read mac_addresses <<< $(/usr/sbin/lshw -c network -json | jq -s '.[] | .serial' | tr -d '"' | tr '[:space:]' '|' | sed 's/[|]$//g')
#    echo $mac_addresses
#}
# Gets all system mac addresses except for loopback
getMACAddresses() {
    read ifaces <<< $(/sbin/ip -4 -o addr | awk -F'([ /])+' '/global/ {print $2}' | tr '[:space:]' '|' | sed -e 's/^[|]//g' -e 's/[|]$//g')
    read mac_addresses <<< $(/sbin/ip -0 addr | awk 'ORS=NR%2?FS:RS' | awk "/$ifaces/ {print \$11}" | tr '[:space:]' '|' | sed -e 's/^[|]//g' -e 's/[|]$//g')
    echo $mac_addresses
}
# Gets all macs and types.
getMACTypes() {
    read macandtypes <<< $(/usr/sbin/lshw -c network -json | jq -s '.[] | .serial + " " + .handle' | tr -d '"' | tr '\n' '|' | sed 's/[|]$//g')
    echo $macandtypes
}
# Verifies that there is a network interface
verifyNetworkConnection() {
    dots "Verifying network interface configuration"
    local count=$(/sbin/ip addr | awk -F'[ /]+' '/global/{print $3}' | wc -l)
    if [[ -z $count || $count -lt 1 ]]; then
        echo "Failed"
        debugPause
        handleError "No network interfaces found (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    echo "Done"
    debugPause
}
# Verifies that the OS is valid for resizing
validResizeOS() {
    [[ $osid != @([1-2]|4|[5-7]|9|10|11|50|51) ]] && handleError "Invalid operating system ID: $osname ($osid) (${FUNCNAME[0]})\n   Args Passed: $*"
}
# Gets the graphics information from the system
getGraphics() {
    local graphics_info vendor product
    graphics_info=$(lshw -json -C display | jq -r '(if type == "array" then .[] elif type == "object" then . else empty end) | select(.vendor != null) | "\(.vendor),\(.product)"')

    graphics_vendors_array=()
    graphics_products_array=()
    while IFS=',' read -r vendor product; do
        graphics_vendors_array+=("$vendor")
        graphics_products_array+=("$product")
    done <<< "$graphics_info"

    inventory_graphics_vendor=$(IFS=,; echo "${graphics_vendors_array[*]}")
    inventory_graphics_product=$(IFS=,; echo "${graphics_products_array[*]}")

    inventory_graphics_vendor64=$(printf '%s' "$inventory_graphics_vendor" | base64 -w0)
    inventory_graphics_product64=$(printf '%s' "$inventory_graphics_product" | base64 -w0)
}
# Gets the information from the system for inventory
doInventory() {
    getGraphics
    sysman=$(dmidecode -s system-manufacturer)
    sysproduct=$(dmidecode -s system-product-name)
    sysversion=$(dmidecode -s system-version)
    sysserial=$(dmidecode -s system-serial-number)
    sysuuid=$(dmidecode -s system-uuid)
    sysuuid=${sysuuid,,}
    systype=$(dmidecode -t 3 | grep Type:)
    biosversion=$(dmidecode -s bios-version)
    biosvendor=$(dmidecode -s bios-vendor)
    biosdate=$(dmidecode -s bios-release-date)
    mbman=$(dmidecode -s baseboard-manufacturer)
    mbproductname=$(dmidecode -s baseboard-product-name)
    mbversion=$(dmidecode -s baseboard-version)
    mbserial=$(dmidecode -s baseboard-serial-number)
    mbasset=$(dmidecode -s baseboard-asset-tag)
    cpuman=$(dmidecode -s processor-manufacturer)
    cpuversion=$(dmidecode -s processor-version)
    cpucurrent=$(dmidecode -t 4 | grep 'Current Speed:' | head -n1)
    cpumax=$(dmidecode -t 4 | grep 'Max Speed:' | head -n1)
    mem=$(cat /proc/meminfo | grep MemTotal | tr -d \\0)
    hdinfo=$(hdparm -i $hd 2>/dev/null | grep Model= || smartctl -i $hd | grep -A2 "Model Number" | awk -F ":" '/Model Number:/{gsub(/ /,""); modelno=$NF};/Serial Number:/{gsub(/ /,""); serialno=$NF};/Firmware Version:/{gsub(/ /,""); fwrev=$NF; print "model="modelno", fwrev="fwrev", serialno="serialno}')
    caseman=$(dmidecode -s chassis-manufacturer)
    casever=$(dmidecode -s chassis-version)
    caseserial=$(dmidecode -s chassis-serial-number)
    caseasset=$(dmidecode -s chassis-asset-tag)
    sysman64=$(printf '%s' "$sysman" | base64 -w0)
    sysproduct64=$(printf '%s' "$sysproduct" | base64 -w0)
    sysversion64=$(printf '%s' "$sysversion" | base64 -w0)
    sysserial64=$(printf '%s' "$sysserial" | base64 -w0)
    sysuuid64=$(printf '%s' "$sysuuid" | base64 -w0)
    systype64=$(printf '%s' "$systype" | base64 -w0)
    biosversion64=$(printf '%s' "$biosversion" | base64 -w0)
    biosvendor64=$(printf '%s' "$biosvendor" | base64 -w0)
    biosdate64=$(printf '%s' "$biosdate" | base64 -w0)
    mbman64=$(printf '%s' "$mbman" | base64 -w0)
    mbproductname64=$(printf '%s' "$mbproductname" | base64 -w0)
    mbversion64=$(printf '%s' "$mbversion" | base64 -w0)
    mbserial64=$(printf '%s' "$mbserial" | base64 -w0)
    mbasset64=$(printf '%s' "$mbasset" | base64 -w0)
    cpuman64=$(printf '%s' "$cpuman" | base64 -w0)
    cpuversion64=$(printf '%s' "$cpuversion" | base64 -w0)
    cpucurrent64=$(printf '%s' "$cpucurrent" | base64 -w0)
    cpumax64=$(printf '%s' "$cpumax" | base64 -w0)
    mem64=$(printf '%s' "$mem" | base64 -w0)
    hdinfo64=$(printf '%s' "$hdinfo" | base64 -w0)
    caseman64=$(printf '%s' "$caseman" | base64 -w0)
    casever64=$(printf '%s' "$casever" | base64 -w0)
    caseserial64=$(printf '%s' "$caseserial" | base64 -w0)
    caseasset64=$(printf '%s' "$caseasset" | base64 -w0)
}
# Gets the location of the SAM registry if found
getSAMLoc() {
    local parent="${1:-/ntfs}" component
    sam=''
    for component in Windows System32 config; do
        parent=$(rootpxe_resolve_casefold_directory "$parent" "$component") || return 1
    done
    sam=$(rootpxe_resolve_casefold_file "$parent" SAM) || return 1
}
# Prints a completed task-console line with a fixed level/body boundary.
# Messages are wrapped before 80 columns.  Only callers decide which values
# are safe to render.
rootpxe_console_message() {
    local level="$1" message="${2-}" line chunk
    case $level in
        INFO|WARN|ERROR) ;;
        *) return 1 ;;
    esac
    while IFS= read -r line || [[ -n $line ]]; do
        while (( ${#line} > 72 )); do
            chunk=${line:0:72}
            printf '%-7s %s\n' "[$level]" "$chunk"
            line=${line:72}
        done
        printf '%-7s %s\n' "[$level]" "$line"
    done <<<"$message"
}

# Prints a levelled interactive prompt without a trailing newline so callers
# can immediately read user input while keeping the console column aligned.
rootpxe_console_prompt() {
    local level="$1" message="${2-}"
    case $level in
        INFO|WARN|ERROR) ;;
        *) return 1 ;;
    esac
    printf '%-7s %s' "[$level]" "$message"
}

# Appends dots to a progress message while preserving its caller's inline
# result contract (for example, `dots ...; echo Done`).  The last segment uses
# a shorter fixed body width so the usual result text remains within 80 columns.
#
# $1 Progress message
dots() {
    local str="$*" chunk pad body_width=64
    [[ -z $str ]] && handleError "No string passed (${FUNCNAME[0]})\n   Args Passed: $*"
    while (( ${#str} > body_width )); do
        chunk=${str:0:body_width}
        printf '%-7s %s\n' '[INFO]' "$chunk"
        str=${str:body_width}
    done
    pad=$(printf '%0.1s' "."{1..64})
    printf '%-7s %s%*.*s' '[INFO]' "$str" 0 "$((body_width-${#str}))" "$pad"
}
# Enables write caching on the disk passed
# If the disk does not support write caching this does nothing
#
# $1 is the drive
enableWriteCache()  {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    wcache=$(hdparm -W $disk 2>/dev/null | tr -d '[[:space:]]' | awk -F= '/.*write-caching=/{print $2}')
    if [[ -z $wcache || $wcache == notsupported ]]; then
        rootpxe_console_message WARN 'Write caching is not supported.'
        debugPause
        return
    fi
    dots "Enabling write cache"
    hdparm -W1 $disk >/dev/null 2>&1
    case $? in
        0)
            echo "Enabled"
            ;;
        *)
            echo "Failed"
            debugPause
            handleWarning "Could not set caching status (${FUNCNAME[0]})"
            return
            ;;
    esac
    debugPause
}
# Accept only the exact dosfstools 4.2 dirty-bit diagnostic observed on
# PXEOS.  Exit status 1 alone is not sufficient: it also represents other
# recoverable errors and internal inconsistencies.  The only permitted boot
# difference is the primary dirty-state byte 65:01/00; every other difference
# remains fatal.  LC_ALL=C makes this
# parser stable; the optional three-line CP850 fallback is emitted by builds
# whose iconv cannot convert to ANSI_X3.4-1968 in that locale.
rootpxe_fat_dirty_only_diagnostic() {
    local output_file="$1"
    [[ -r $output_file ]] || return 1
    LC_ALL=C awk '
        BEGIN { version=dirty=remove=unchanged=stats=0; cp_to=cp_from=cp_internal=0; boot_intro=boot_detail=boot_diff=boot_skip=0; invalid=0 }
        /^fsck\.fat 4\.2 \(2021-01-31\)$/ { version++; next }
        /^There are differences between boot sector and its backup\.$/ { boot_intro++; next }
        /^This is mostly harmless\. Differences: \(offset:original\/backup\)$/ { boot_detail++; next }
        /^  65:01\/00$/ { boot_diff++; next }
        /^  Not automatically fixing this\.$/ { boot_skip++; next }
        /^Dirty bit is set\. Fs was not properly unmounted and some data may be corrupt\.$/ { dirty++; next }
        /^ Automatically removing dirty bit\.$/ { remove++; next }
        /^Leaving filesystem unchanged\.$/ { unchanged++; next }
        /^Cannot initialize conversion from codepage 850 to ANSI_X3\.4-1968: Invalid argument$/ { cp_to++; next }
        /^Cannot initialize conversion from ANSI_X3\.4-1968 to codepage 850: Invalid argument$/ { cp_from++; next }
        /^Using internal CP850 conversion table$/ { cp_internal++; next }
        /^[^:[:cntrl:]]+: [0-9]+ files, [0-9]+\/[0-9]+ clusters$/ { stats++; next }
        /^[[:space:]]*$/ { next }
        { invalid=1 }
        END { exit !(invalid == 0 && version == 1 && dirty == 1 && remove == 1 && unchanged == 1 && stats == 1 && ((boot_intro == 0 && boot_detail == 0 && boot_diff == 0 && boot_skip == 0) || (boot_intro == 1 && boot_detail == 1 && boot_diff == 1 && boot_skip == 1)) && ((cp_to == 0 && cp_from == 0 && cp_internal == 0) || (cp_to == 1 && cp_from == 1 && cp_internal == 1))) }
    ' "$output_file"
}

rootpxe_fat_require_unmounted() {
    local part="${1:-}" mount_output mount_state
    [[ -n $part ]] || return 16
    command -v findmnt >/dev/null 2>&1 || { printf 'PXEOS cannot check FAT mount state: findmnt is unavailable.\n' >&2; return 16; }
    if mount_output=$(LC_ALL=C findmnt -rn -S "$part" 2>&1); then
        mount_state=0
    else
        mount_state=$?
    fi
    # Exit 1 with no diagnostic means no matching mount.  A mounted target,
    # an error exit, or even a diagnostic accompanying exit 1 is not proof
    # that the target is safe for fsck.
    [[ $mount_state -eq 1 && -z $mount_output ]] || { printf 'PXEOS cannot confirm an unmounted FAT target (findmnt status %s).\n' "$mount_state" >&2; return 16; }
}

rootpxe_fat_growth_preflight() {
    local part="$1" output_file="$2" status repair_status
    [[ -n $part && -n $output_file ]] || return 16
    rootpxe_fat_require_unmounted "$part" >"$output_file" 2>&1 || return 16
    LC_ALL=C fsck.fat -n "$part" >"$output_file" 2>&1
    status=$?
    [[ $status -eq 0 ]] && return 0
    [[ $status -eq 1 ]] && rootpxe_fat_dirty_only_diagnostic "$output_file" || return "$status"
    rootpxe_fat_require_unmounted "$part" >>"$output_file" 2>&1 || return 16
    printf '\nPXEOS accepted the exact dirty-bit-only diagnostic; running fsck.fat -a.\n' >>"$output_file"
    if LC_ALL=C fsck.fat -a "$part" >>"$output_file" 2>&1; then
        repair_status=0
    else
        repair_status=$?
    fi
    [[ $repair_status -eq 0 || $repair_status -eq 1 ]] || return "$repair_status"
    printf '\nPXEOS verifying FAT after automatic repair.\n' >>"$output_file"
    rootpxe_fat_require_unmounted "$part" >>"$output_file" 2>&1 || return 16
    LC_ALL=C fsck.fat -n "$part" >>"$output_file" 2>&1
}

# Expands partitions, as needed/capable
#
# $1 is the partition
# $2 is the fixed size partitions (can be empty)
expandPartition() {
    local part="$1"
    local fixed="$2"
    local required_growth="${3:-}"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk=""
    local part_number=0
    local e2fsck_status=0
    getDiskFromPartition "$part"
    getPartitionNumber "$part"
    local is_fixed=$(echo $fixed | awk "/(^$part_number:|:$part_number:|:$part_number$|^$part_number$)/{print 1}")
    if [[ $is_fixed -eq 1 ]]; then
        rootpxe_console_message INFO "Not expanding $part: fixed size."
        debugPause
        return
    fi
    local fstype=""
    fsTypeSetting $part
    local fs_raw1='' fs_raw2=''
    case $fstype in
        ntfs)
            rootpxe_diagnostic_begin ntfsresize.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
            fs_raw1=$rootpxe_log_raw_path
            dots "Resizing $fstype volume ($part)"
            yes | rootpxe_diagnostic_call ntfsresize.log "$fs_raw1" overwrite ntfsresize $part -fbP
            case $? in
                0)
                    echo "Done"
                    ;;
                *)
                    echo "Failed"
                    debugPause
                    handleError "Could not resize $part (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                    ;;
            esac
            debugPause
            resetFlag "$part"
            ;;
        extfs)
            rootpxe_diagnostic_begin e2fsck.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
            fs_raw1=$rootpxe_log_raw_path
            rootpxe_diagnostic_begin resize2fs.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
            fs_raw2=$rootpxe_log_raw_path
            dots "Resizing $fstype volume ($part)"
            rootpxe_diagnostic_call e2fsck.log "$fs_raw1" internal rootpxe_e2fsck_preflight "$part" "$fs_raw1"
            e2fsck_status=$?
            if [[ $e2fsck_status -ne 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not check before resize (${FUNCNAME[0]})\n   Exit code: $e2fsck_status\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
            fi
            rootpxe_diagnostic_call resize2fs.log "$fs_raw2" overwrite resize2fs "$part"
            case $? in
                0)
                    ;;
                *)
                    echo "Failed"
                    debugPause
                    handleError "Could not resize $part (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw2")\n   Args Passed: $*"
                    ;;
            esac
            rootpxe_diagnostic_call e2fsck.log "$fs_raw1" internal rootpxe_e2fsck_preflight "$part" "$fs_raw1"
            e2fsck_status=$?
            if [[ $e2fsck_status -ne 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not check after resize (${FUNCNAME[0]})\n   Exit code: $e2fsck_status\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
            fi
            echo "Done"
            ;;
        btrfs)
            rootpxe_diagnostic_begin btrfs.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
            fs_raw1=$rootpxe_log_raw_path
            # Based on community discussion from @mstabrin
            dots "Resizing $fstype volume ($part)"
            (
                btrfs_mounted=no
                rootpxe_btrfs_grow_cleanup() {
                    trap - EXIT HUP INT TERM
                    if [[ $btrfs_mounted == yes ]]; then
                        if umount /tmp/btrfs >/dev/null 2>&1; then
                            btrfs_mounted=no
                        fi
                    fi
                }
                trap rootpxe_btrfs_grow_cleanup EXIT
                trap 'exit 143' TERM
                trap 'exit 130' INT
                trap 'exit 129' HUP
                if [[ ! -d /tmp/btrfs ]]; then
                    rootpxe_diagnostic_call btrfs.log "$fs_raw1" append mkdir -p /tmp/btrfs || exit 10
                fi
                rootpxe_diagnostic_call btrfs.log "$fs_raw1" append mount -t btrfs "$part" /tmp/btrfs || exit 11
                btrfs_mounted=yes
                if ! rootpxe_diagnostic_call btrfs.log "$fs_raw1" append btrfs filesystem resize max /tmp/btrfs; then
                    rootpxe_diagnostic_call btrfs.log "$fs_raw1" append umount /tmp/btrfs || true
                    btrfs_mounted=no
                    exit 12
                fi
                if ! rootpxe_diagnostic_call btrfs.log "$fs_raw1" append umount /tmp/btrfs; then
                    btrfs_mounted=no
                    exit 13
                fi
                btrfs_mounted=no
                exit 0
            )
            case $? in
                0) echo "Done" ;;
                10)
                    echo "Failed"
                    debugPause
                    handleError "Could not create /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                    ;;
                11)
                    echo "Failed"
                    debugPause
                    handleError "Could not mount $part to /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                    ;;
                12)
                    echo "Failed"
                    debugPause
                    handleError "Could not resize btrfs partition (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                    ;;
                *)
                    echo "Failed"
                    debugPause
                    handleError "Could not unmount $part from /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                    ;;
            esac
            ;;
        f2fs)
            if [[ $type == "down" ]]; then
                rootpxe_diagnostic_begin f2fs-resize.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
                fs_raw1=$rootpxe_log_raw_path
                dots "Resizing $fstype volume ($part)"
                rootpxe_diagnostic_call f2fs-resize.log "$fs_raw1" append resize.f2fs $part
                if [[ $? -gt 0 ]]; then
                    echo "Failed"
                    debugPause
                    handleError "Could not expand f2fs partition (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n  Args Passed: $*"
                fi
                echo "Done"
            fi
            ;;
        fat)
            # The resolved deployment layout is the sole source of partition
            # geometry.  pxeosfatgrow only expands the FAT filesystem inside
            # the already-expanded partition and never edits its table entry.
            if [[ $type == "down" ]]; then
                rootpxe_diagnostic_begin fat-fsck.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
                fs_raw1=$rootpxe_log_raw_path
                rootpxe_diagnostic_begin fat-grow.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
                fs_raw2=$rootpxe_log_raw_path
                dots "Resizing $fstype volume ($part)"
                command -v fsck.fat >/dev/null 2>&1 || { echo "Failed"; debugPause; handleError "FAT filesystem check tool is unavailable for $part (${FUNCNAME[0]})"; }
                command -v pxeosfatgrow >/dev/null 2>&1 || { echo "Failed"; debugPause; handleError "FAT grow tool is unavailable for $part (${FUNCNAME[0]})"; }
                rootpxe_diagnostic_call fat-fsck.log "$fs_raw1" internal rootpxe_fat_growth_preflight "$part" "$fs_raw1" || { echo "Failed"; debugPause; handleError "FAT filesystem check failed before growth for $part (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"; }
                rootpxe_diagnostic_call fat-grow.log "$fs_raw2" overwrite pxeosfatgrow "$part" || { echo "Failed"; debugPause; handleError "Could not grow FAT filesystem on $part (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw2")\n   Args Passed: $*"; }
                rootpxe_diagnostic_call fat-fsck.log "$fs_raw1" overwrite rootpxe_fat_require_unmounted "$part" || { echo "Failed"; debugPause; handleError "FAT mount state check failed after growth for $part (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"; }
                LC_ALL=C rootpxe_diagnostic_call fat-fsck.log "$fs_raw1" overwrite fsck.fat -n "$part" || { echo "Failed"; debugPause; handleError "FAT filesystem check failed after growth for $part (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"; }
                echo "Done"
            fi
            ;;
        xfs)
            if [[ $type == "down" ]]; then
                rootpxe_diagnostic_begin xfs-grow.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
                fs_raw1=$rootpxe_log_raw_path
                dots "Attempting to resize $fstype volume ($part)"

                # The resolved deployment layout already owns partition
                # geometry.  Do not overwrite it with a later 100% end or
                # infer free space from a second partition-table scan.
                (
                    xfs_mount=""
                    xfs_mounted=no
                    rootpxe_xfs_grow_cleanup() {
                        trap - EXIT HUP INT TERM
                        if [[ $xfs_mounted == yes && -n $xfs_mount ]]; then
                            if umount "$xfs_mount" >/dev/null 2>&1; then
                                xfs_mounted=no
                            fi
                        fi
                        if [[ -n $xfs_mount && -d $xfs_mount && $xfs_mounted == no ]]; then
                            rmdir "$xfs_mount" >/dev/null 2>&1 || true
                        fi
                    }
                    trap rootpxe_xfs_grow_cleanup EXIT
                    trap 'exit 143' TERM
                    trap 'exit 130' INT
                    trap 'exit 129' HUP
                    xfs_mount=$(mktemp -d /tmp/rootpxe-xfs-grow.XXXXXX) || exit 10
                    rootpxe_diagnostic_call xfs-grow.log "$fs_raw1" append mount -t xfs -o rw,nouuid "$part" "$xfs_mount" || exit 11
                    xfs_mounted=yes
                    rootpxe_diagnostic_call xfs-grow.log "$fs_raw1" append xfs_growfs "$xfs_mount" || exit 12
                    rootpxe_diagnostic_call xfs-grow.log "$fs_raw1" append umount "$xfs_mount" || exit 13
                    xfs_mounted=no
                    rmdir "$xfs_mount" >/dev/null 2>&1 || exit 14
                    xfs_mount=""
                    exit 0
                )
                case $? in
                    0) echo "Done" ;;
                    10)
                        echo "Failed"
                        debugPause
                        handleError "Could not create XFS grow mountpoint (${FUNCNAME[0]})\n   Args Passed: $*"
                        ;;
                    11)
                        echo "Failed"
                        debugPause
                        handleError "Could not mount $part for XFS growth (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                        ;;
                    12)
                        echo "Failed"
                        debugPause
                        handleError "Could not grow XFS partition $part (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                        ;;
                    13)
                        echo Failed
                        debugPause
                        handleError "Could not unmount $part from XFS grow mountpoint (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                        ;;
                    *)
                        echo Failed
                        debugPause
                        handleError "Could not clean XFS grow mountpoint (${FUNCNAME[0]})\n   Args Passed: $*"
                        ;;
                esac
            fi
            ;;
        *)
            if [[ $required_growth == required ]]; then
                echo "Failed"
                debugPause
                handleError "Could not expand $part: $fstype is not supported for a required filesystem growth (${FUNCNAME[0]})\n   Args Passed: $*"
            else
                rootpxe_console_message INFO "Not expanding $part: $fstype is not supported."
                debugPause
            fi
            ;;
    esac
    debugPause
    runPartprobe "$disk"
    rootpxe_diagnostic_cleanup
}
# Check if partition is bitlocked
#
# Bitlocker To Go GUIDs (we probably never need those but as I spend time
# to understand those are in RAW mode I'll leave them in the code for now):
# 3bd66749292ed84a8399f6a339e3d001 - INFORMATION_OFFSET_GUID
# 3b4da89280dd0e4d9e4eb1e3284eaed8 - EOW_INFORMATION_OFFSET_GUID
#
# $1 is the partition
isBitlockedPartition() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local is_bitlocked=$(dd if=$part bs=512 count=1 2>&1 | grep -ie '-FVE-FS-')
    if [[ -n $is_bitlocked ]]; then
        handleError "Found bitlocker signature in partition $part header. Please disable BITLOCKER before capturing an image. (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
}
# Gets the filesystem type of the partition passed
#
# $1 is the partition
fsTypeSetting() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local blk_fs=$(blkid -po udev $part | awk -F= '/FS_TYPE=/{print $2}')
    case $blk_fs in
        apfs)
            fstype="apfs"
            ;;
        btrfs)
            fstype="btrfs"
            ;;
        ext[2-4])
            fstype="extfs"
            ;;
        f2fs)
            fstype="f2fs"
            ;;
        hfsplus)
            fstype="hfsp"
            ;;
        LVM2_member)
            fstype="lvm"
            ;;
        ntfs)
            fstype="ntfs"
            ;;
        swap)
            fstype="swap"
            ;;
        vfat)
            fstype="fat"
            ;;
        xfs)
            fstype="xfs"
            ;;
        *)
            fstype="imager"
            ;;
    esac
}
# Gets the partition entry name
#
# $1 is the partition
getPartName() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    partname=$(blkid -po udev $part | awk -F= '/PART_ENTRY_NAME=/{print $2}')
}
# Gets the partition entry type
#
# $1 is the partition
getPartType() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    parttype=$(blkid -po udev $part | awk -F= '/PART_ENTRY_TYPE=/{print $2}')
}
# Gets the entry schemed (dos, gpt, etc...)
#
# $1 is the partition
getPartitionEntryScheme() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    scheme=$(blkid -po udev $part | awk -F= '/PART_ENTRY_SCHEME=/{print $2}')
}
# Checks if the partition is dos extended (mbr with logical parts)
#
# $1 is the partition
partitionIsDosExtended() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local scheme=""
    getPartitionEntryScheme "$part"
    debugEcho "scheme = $scheme" 1>&2
    case $scheme in
        dos)
            local parttype=""
            getPartType "$part"
            debugEcho "parttype = $parttype" 1>&2
            [[ ${parttype,,} == +(5|f|85|0x5|0xf|0x85) ]] && echo "yes" || echo "no"
            ;;
        *)
            echo "no"
            ;;
    esac
    debugPause
}
# Returns the block size of a partition
#
# $1 is the partition
# $2 is the variable to set
getPartBlockSize() {
    local part="$1"
    local varVar="$2"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $varVar ]] && handleError "No variable to set passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local block_size_value
    block_size_value=$(blockdev --getpbsz "$part") || return 1
    printf -v "$varVar" '%s' "$block_size_value"
}
# Moves partitions if possible for upload (resizable images only)
#
# $1 is the partition
# $2 is the previous partition
movePartition() {
    local part="$1"
    local prevPart="$2"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # Skip if we don't know about the previous partition, e.g. call on the very first partition
    [[ -z $prevPart ]] && return
    local disk=""
    local prevPartStart prevPartSize currPartStart currPartSize newStart row
    getDiskFromPartition "$part" || return 1
    local tmp_file1="/tmp/move1.$$"
    local tmp_file2="/tmp/move2.$$"
    rm -f /tmp/move{1,2}.*
    saveSfdiskPartitions "$disk" "$tmp_file1" || return 1
    row=$(awk -v part="$prevPart" '$1 == part {
        count++; split($0, fields, ","); start=fields[1]; size=fields[2]
        sub(/.*start=[[:space:]]*/, "", start); sub(/.*size=[[:space:]]*/, "", size)
        gsub(/[[:space:]]/, "", start); gsub(/[[:space:]]/, "", size)
        if (start !~ /^[0-9]+$/ || size !~ /^[1-9][0-9]*$/) bad=1
      } END { if (count != 1 || bad) exit 1; print start, size }' "$tmp_file1") || return 1
    read -r prevPartStart prevPartSize <<<"$row"
    row=$(awk -v part="$part" '$1 == part {
        count++; split($0, fields, ","); start=fields[1]; size=fields[2]
        sub(/.*start=[[:space:]]*/, "", start); sub(/.*size=[[:space:]]*/, "", size)
        gsub(/[[:space:]]/, "", start); gsub(/[[:space:]]/, "", size)
        if (start !~ /^[0-9]+$/ || size !~ /^[1-9][0-9]*$/) bad=1
      } END { if (count != 1 || bad) exit 1; print start, size }' "$tmp_file1") || return 1
    read -r currPartStart currPartSize <<<"$row"
    newStart=$(calculate "${prevPartStart}+${prevPartSize}")
    [[ $newStart =~ ^[1-9][0-9]*$ ]] || return 1
    if [[ $currPartStart -gt $newStart ]]; then
        rootpxe_console_message INFO "Moving $part to close the gap after $prevPart."
        debugPause
        processSfdisk "$tmp_file1" move "$part" "$newStart" > "$tmp_file2" || return 1
        [[ -s $tmp_file2 ]] || return 1
        if [[ $ismajordebug -gt 0 ]]; then
            majorDebugEcho "Partition table *before* moving $part:"
            cat $tmp_file1
            majorDebugPause
            majorDebugEcho "Partition table *after* moving $part - will be applied when you hit ENTER:"
            cat $tmp_file2
            majorDebugPause
        fi
        applySfdiskPartitions "$disk" "$tmp_file2"
    fi
}
# Shrinks partitions for upload (resizable images only)
#
# $1 is the partition
# $2 is the fstypes file location
# $3 is the fixed partition numbers empty ok
shrinkPartition() {
    local part="$1"
    local fstypefile="$2"
    local fixed="$3"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $fstypefile ]] && handleError "No type file passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk=""
    local part_number=0
    getDiskFromPartition "$part"
    getPartitionNumber "$part"
    local is_fixed=$(echo $fixed | awk "/(^$part_number:|:$part_number:|:$part_number$|^$part_number$)/{print 1}")
    if [[ $is_fixed -eq 1 ]]; then
        rootpxe_console_message INFO "Not shrinking $part: fixed size."
        debugPause
        return
    fi
    local fstype=""
    fsTypeSetting "$part"
    echo "$part $fstype" >> $fstypefile
    local size=0
    local tmpoutput=""
    local sizentfsresize=0
    local sizeextresize=0
    local tmp_success=""
    local test_string=""
    local do_resizefs=0
    local do_resizepart=0
    local extminsize=0
    local block_size=0
    local sizeextresize=0
    local adjustedfdsize=0
    local part_block_size=0
    local e2fsck_status=0
    local fs_raw1='' fs_raw2=''
    case $fstype in
        ntfs)
            rootpxe_diagnostic_begin ntfsresize.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
            fs_raw1=$rootpxe_log_raw_path
            rootpxe_diagnostic_call ntfsresize.log "$fs_raw1" overwrite ntfsresize -fivP $part
            if [[ ! $? -eq 0 ]]; then
                rootpxe_console_message INFO "Not shrinking $part: trying fixed size."
                debugPause
                echo "$(cat "$imagePath/d1.fixed_size_partitions" | tr -d \\0):${part_number}" > "$imagePath/d1.fixed_size_partitions"
                rootpxe_diagnostic_cleanup
                return
                #handleError " * (${FUNCNAME[0]})\n    Args Passed: $*\n\nFatal Error, unable to find size data out on $part. Cmd: ntfsresize -f -i -v -P $part"
            fi
            tmpoutput=$(cat "$fs_raw1" | tr -d \\0)
            size=$(cat "$fs_raw1" | tr -d \\0 | sed -n 's/.*you might resize at\s\+\([0-9]\+\).*$/\1/pi')
[[ -z $size ]] && handleError "${FUNCNAME[0]}\n   Args Passed: $*\n\nFatal error: unable to determine possible NTFS size.\nRunning ntfsresize again with full output; please wait.\n$(cat "$fs_raw1" | tr -d \\0)"
            local min_slack_bytes=$((500 * 1024 * 1024))

            # percent-based slack, in bytes (integer math)
            # NOTE: relies on your calculate() handling basic math; if calculate uses bc, this is fine too.
            local sizeadd_bytes
            sizeadd_bytes=$(calculate "${percent}/100*${size}")
            [[ -z $sizeadd_bytes ]] && sizeadd_bytes=0

            # ensure at least 500MB slack
            local slack_bytes="$sizeadd_bytes"
            if [[ $slack_bytes -lt $min_slack_bytes ]]; then
                slack_bytes=$min_slack_bytes
            fi

            # target size in KiB for ntfsresize
            # (bytes -> KiB), and add slack (also bytes -> KiB)
            # Keep the private raw buffer until this operation has finished.
            sizentfsresize=$(calculate "(${size}+${slack_bytes})/1024")
[[ -z $sizentfsresize || $sizentfsresize -lt 1 ]] && handleError "${FUNCNAME[0]}\n   Args Passed: $*\n\nFatal error: unable to determine NTFS target size with 500MB minimum slack."

            rootpxe_console_message INFO "Possible resize partition size with slack: ${sizentfsresize}k."
            rootpxe_console_message INFO "Possible resize partition size: ${sizentfsresize}k."
            dots "Running resize test $part"
            yes | rootpxe_diagnostic_call ntfsresize.log "$fs_raw1" overwrite ntfsresize -fns ${sizentfsresize}k ${part}
            local ntfsstatus="$?"
            tmpoutput=$(cat "$fs_raw1" | tr -d \\0)
            test_string=$(cat "$fs_raw1" | egrep -io "(ended successfully|bigger than the device size|volume size is already OK)" | tr -d '[[:space:]]' | tr -d \\0)
            echo "Done"
            debugPause
            # Keep the private raw buffer until this operation has finished.
            case $test_string in
                endedsuccessfully)
                    rootpxe_console_message INFO 'Resize test completed successfully.'
                    do_resizefs=1
                    do_resizepart=1
                    ntfsstatus=0
                    ;;
                biggerthanthedevicesize)
                    rootpxe_console_message INFO "Not resizing filesystem $part: partition is too small."
                    echo "$(cat ${imagePath}/d1.fixed_size_partitions | tr -d \\0):${part_number}" > "$imagePath/d1.fixed_size_partitions"
                    ntfsstatus=0
                    ;;
                volumesizeisalreadyOK)
                    rootpxe_console_message INFO "Not resizing filesystem $part: already sized correctly."
                    do_resizepart=1
                    ntfsstatus=0
                    ;;
            esac
            [[ ! $ntfsstatus -eq 0 ]] && handleError "Resize test failed!\n    Info: $tmpoutput\n    (${FUNCNAME[0]})\n    Args Passed: $*"
            if [[ $do_resizefs -eq 1 ]]; then
                debugPause
                dots "Resizing filesystem"
                yes | rootpxe_diagnostic_call ntfsresize.log "$fs_raw1" overwrite ntfsresize -fs ${sizentfsresize}k ${part}
                case $? in
                    0)
                        echo "Done"
                        rootpxe_capture_note_partition_shrunk "$part" "$fstype"
                        ;;
                    *)
                        echo "Failed"
                        debugPause
                        handleError "Could not resize disk (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                        ;;
                esac
            fi
            if [[ $do_resizepart -eq 1 ]]; then
                debugPause
                dots "Resizing partition $part"
                getPartBlockSize "$part" "part_block_size"
                case $osid in
                    [1-2]|4)
                        resizePartition "$part" "$(calculate "$sizentfsresize*1024")" "$imagePath"
                        rootpxe_capture_note_partition_shrunk "$part" "$fstype"
                        [[ $osid -eq 2 ]] && correctVistaMBR "$disk"
                        ;;
                    [5-7]|9|10|11)
                        [[ $part_number -eq $win7partcnt ]] && part_start=$(blkid -po udev $part 2>/dev/null | awk -F= '/PART_ENTRY_OFFSET=/{printf("%.0f\n",$2*'$part_block_size'/1000)}') || part_start=1048576
                        if [[ -z $part_start || $part_start -lt 1 ]]; then
                            echo "Failed"
                            debugPause
                            handleError "Unable to determine disk start location (${FUNCNAME[0]})\n   Args Passed: $*"
                        fi
                        adjustedfdsize=$(calculate "${sizentfsresize}*1024")
                        resizePartition "$part" "$adjustedfdsize" "$imagePath"
                        rootpxe_capture_note_partition_shrunk "$part" "$fstype"
                        ;;
                esac
                echo "Done"
            fi
            resetFlag "$part"
            ;;
        extfs)
            rootpxe_diagnostic_begin e2fsck.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
            fs_raw1=$rootpxe_log_raw_path
            rootpxe_diagnostic_begin resize2fs.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
            fs_raw2=$rootpxe_log_raw_path
            dots "Checking $fstype volume ($part)"
            rootpxe_diagnostic_call e2fsck.log "$fs_raw1" internal rootpxe_e2fsck_preflight "$part" "$fs_raw1"
            e2fsck_status=$?
            if [[ $e2fsck_status -ne 0 ]]; then
                echo "Failed"
                debugPause
                handleError "e2fsck failed to check $part (${FUNCNAME[0]})\n   Exit code: $e2fsck_status\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
            fi
            echo "Done"
            debugPause
            extminsize=$(resize2fs -P $part 2>/dev/null | awk -F': ' '{print $2}')
            block_size=$(dumpe2fs -h $part 2>/dev/null | awk '/^Block[ ]size:/{print $3}')
            size=$(calculate "${extminsize}*${block_size}")
            local sizeadd=$(calculate "${percent}/100*${size}")
            sizeextresize=$(calculate "${size}+${sizeadd}")
            [[ -z $sizeextresize || $sizeextresize -lt 1 ]] && handleError "Error calculating the new size of extfs ($part) (${FUNCNAME[0]})\n   Args Passed: $*"
            dots "Shrinking $fstype volume ($part)"
            rootpxe_diagnostic_call resize2fs.log "$fs_raw2" overwrite resize2fs "$part" -M
            case $? in
                0)
                    echo "Done"
                    rootpxe_capture_note_partition_shrunk "$part" "$fstype"
                    ;;
                *)
                    echo "Failed"
                    debugPause
                    handleError "Could not shrink $fstype volume ($part) (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw2")\n   Args Passed: $*"
                    ;;
            esac
            debugPause
            dots "Shrinking $part partition"
            resizePartition "$part" "$sizeextresize" "$imagePath"
            rootpxe_capture_note_partition_shrunk "$part" "$fstype"
            echo "Done"
            debugPause
            dots "Checking $fstype volume ($part)"
            rootpxe_diagnostic_call e2fsck.log "$fs_raw1" internal rootpxe_e2fsck_preflight "$part" "$fs_raw1"
            e2fsck_status=$?
            if [[ $e2fsck_status -ne 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not check expanded volume ($part) (${FUNCNAME[0]})\n   Exit code: $e2fsck_status\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
            fi
            echo "Done"
            ;;
        btrfs)
            rootpxe_diagnostic_begin btrfs.log || { handleError "Could not collect raw filesystem diagnostic"; return 1; }
            fs_raw1=$rootpxe_log_raw_path
            # Based on community discussion from @mstabrin
            # btrfs deployment completion script notes
            dots "Shrinking $part partition"
            if [[ ! -d /tmp/btrfs ]]; then
                rootpxe_diagnostic_call btrfs.log "$fs_raw1" append mkdir /tmp/btrfs
                if [[ $? -gt 0 ]]; then
                    echo "Failed"
                    debugPause
                    handleError "Could not create /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
                fi
            fi
            rootpxe_diagnostic_call btrfs.log "$fs_raw1" append mount -t btrfs $part /tmp/btrfs
            if [[ $? -gt 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not mount $part to /tmp/btrfs (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
            fi
            local free_size_original=$(btrfs filesystem usage -b /tmp/btrfs | grep unallocated | grep -Eo '[0-9]+')
            local fsize_pct=$(calculate_float "${percent}/100")
            local mult_val=$(calculate_float "1-${fsize_pct}")
            local free_size=$(calculate "${mult_val}*${free_size_original}")
            local btrfs_resize_status=1
            while :; do
                if rootpxe_diagnostic_call btrfs.log "$fs_raw1" append btrfs filesystem resize -${free_size} /tmp/btrfs; then
                    btrfs_resize_status=0
                    break
                fi
                if [[ $(echo "${mult_val} <= 0" | bc -l) -gt 0 ]]; then
                    break
                fi
                mult_val=$(calculate_float "${mult_val} - 0.05")
                free_size=$(calculate "${mult_val}*${free_size_original}")
            done
            if [[ $btrfs_resize_status -ne 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not shrink btrfs volume ($part) (${FUNCNAME[0]})\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*"
            fi
            rootpxe_capture_note_partition_shrunk "$part" "$fstype"
            rootpxe_diagnostic_call btrfs.log "$fs_raw1" append umount /tmp/btrfs
            if [[ $? -gt 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Could not unmount $part from /tmp/btrfs (${FUNCNAME[0]}\n   Info: $(cat "$fs_raw1")\n   Args Passed: $*)"
            fi
            echo "Done"
            ;;
        f2fs)
            rootpxe_console_message WARN 'F2FS partitions cannot be shrunk.'
            ;;
        xfs)
            rootpxe_console_message WARN 'XFS partitions cannot be shrunk.'
            ;;
        *)
            rootpxe_console_message INFO "Not shrinking $part: $fstype is not supported."
            ;;
    esac
    debugPause
    rootpxe_diagnostic_cleanup
}
# Resets the dirty bits on a partition
#
# $1 is the part
resetFlag() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local fstype=""
    fsTypeSetting "$part"
    case $fstype in
        ntfs)
            dots "Clearing ntfs flag"
            ntfsfix -b -d $part >/dev/null 2>&1
            case $? in
                0)
                    echo "Done"
                    ;;
                *)
                    echo "Failed"
                    ;;
            esac
            ;;
    esac
}
# Counts the partitions containing the fs type as passed
#
# $1 is the disk
# $2 is the part type to look for
# $3 is the variable to store the count into. This is
#    a variable variable
countPartTypes() {
    local disk="$1"
    local parttype="$2"
    local varVar="$3"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $parttype ]] && handleError "No partition type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $varVar ]] && handleError "No variable to set passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local count=0
    local fstype=""
    local parts=""
    local part=""
    getPartitions "$disk"
    for part in $parts; do
        fsTypeSetting "$part"
        case $fstype in
            $parttype)
                let count+=1
                ;;
        esac
    done
    printf -v "$varVar" '%s' "$count"
}
# Writes the image to the disk
#
# $1 = Source File
# $2 = Target
writeImage()  {
    local file="$1"
    local target="$2"
    local source_pid=""
    local source_exitcode=0 source_cleanup_exitcode=''
    local source_status_file=/tmp/rootpxe-restore-source.status source_self_status='' storage_reason=''
    local rootpxe_restore_read_target=unknown
    if [[ $target =~ ^/dev/[A-Za-z0-9_.+-]+(/[A-Za-z0-9_.+-]+)?$ && ${#target} -le 200 ]]; then
        rootpxe_restore_read_target=$target
    fi

    [[ -z $target ]] && handleError "No target to place image passed (${FUNCNAME[0]})"
    rootpxe_validate_runtime_img_format || handleError "PXEOS_STAGE=restore CODE=IMAGE_FORMAT_INVALID REASON=unsupported_or_missing_format"
    local format
    format=$(rootpxe_effective_img_format) || return 1
    local exitcode=0 progress_decoder=0 progress_enabled=no
    rootpxe_write_image_stop_local() {
        if [[ $source_pid =~ ^[0-9]+$ ]]; then
            kill "$source_pid" >/dev/null 2>&1 || true
            source_cleanup_exitcode=0
            wait "$source_pid" >/dev/null 2>&1 || source_cleanup_exitcode=$?
        fi
        if [[ $progress_enabled == yes ]]; then
            rootpxe_partclone_progress_abort >/dev/null 2>&1 || true
            progress_enabled=no
        fi
        rm -f -- /tmp/pigz1 "$source_status_file" >/dev/null 2>&1 || true
    }
    rootpxe_write_image_fail() {
        local reason=$1
        rootpxe_write_image_stop_local
        handleError "$reason"
    }
    rootpxe_require_unused_target_disks "$target" || return 1
    mkfifo /tmp/pigz1 || handleError "PXEOS_STAGE=restore CODE=RESTORE_PIPELINE_SETUP_FAILED REASON=unable_to_create_restore_fifo"
    [[ -n $file ]] || rootpxe_write_image_fail "No source file passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -f $file && ! -L $file && -r $file ]] || rootpxe_write_image_fail "PXEOS_STAGE=restore CODE=RESTORE_SOURCE_UNAVAILABLE REASON=image_source_is_not_readable"
    if ! rootpxe_partclone_progress_start; then
        rootpxe_write_image_fail "PXEOS_STAGE=restore CODE=RESTORE_PROGRESS_SETUP_FAILED REASON=unable_to_start_partclone_stderr_decoder"
    fi
    progress_enabled=yes
    if [[ -n ${rootpxe_partition_progress_restore_key:-} && $format =~ ^(0|5)$ ]]; then
        rootpxe_partition_progress_item "$rootpxe_partition_progress_restore_key" running 0 "开始写入"
        rootpxe_partition_progress_current_item "$rootpxe_partition_progress_restore_key"
    fi
    rm -f -- "$source_status_file" >/dev/null 2>&1 || true
    if declare -F rootpxe_storage_clear_last_reason >/dev/null 2>&1; then
        rootpxe_storage_clear_last_reason >/dev/null 2>&1 || true
    fi
    { rootpxe_storage_read_file "$file"; printf '%s\n' "$?" >"$source_status_file"; } >/tmp/pigz1 &
    source_pid="$!"
    local -a decoder=()
    if [[ ${PIGZ_COMP:--6} == 0 ]]; then
        decoder=(cat)
        rootpxe_console_message INFO 'Imaging with Partclone (uncompressed).'
    elif [[ $format == 0 ]]; then
        decoder=(pigz -dc)
        rootpxe_console_message INFO 'Imaging with Partclone (gzip).'
    else
        decoder=(zstdmt -dc)
        rootpxe_console_message INFO 'Imaging with Partclone (zstd).'
    fi
    if ( set -o pipefail; "${decoder[@]}" </tmp/pigz1 | LC_ALL=C TERM="$rootpxe_partclone_progress_term" partclone.restore "${rootpxe_partclone_progress_args[@]}" -n "Storage Location $storage, Image name $img" -O "$target" -f 1 2>"$rootpxe_partclone_progress_stderr_target" ); then exitcode=0; else exitcode=$?; fi
    if [[ -s $source_status_file ]]; then
        IFS= read -r source_self_status <"$source_status_file" || source_self_status=''
        [[ $source_self_status =~ ^[0-9]+$ ]] || source_self_status=''
    fi
    if [[ -n $source_self_status && $source_self_status -ne 0 && $source_self_status -ne 141 && $source_self_status -ne 143 ]]; then
        if declare -F rootpxe_storage_last_reason >/dev/null 2>&1; then
            storage_reason=$(rootpxe_storage_last_reason 2>/dev/null) || storage_reason=''
        fi
        rootpxe_task_log_append "PXEOS_STAGE=restore target=$rootpxe_restore_read_target source_exitcode=$source_self_status" >/dev/null 2>&1 || true
        rootpxe_write_image_fail "PXEOS_STAGE=restore CODE=RESTORE_SOURCE_FAILED REASON=${storage_reason:-image_transport_or_storage_reader_failed}"
    fi
    [[ $exitcode -ne 0 ]] && rootpxe_write_image_stop_local
    if [[ $progress_enabled == yes ]]; then
        rootpxe_partclone_progress_wait || progress_decoder=$?
    fi
    if [[ $exitcode -eq 0 ]]; then
        if wait "$source_pid"; then
            source_exitcode=0
        else
            source_exitcode=$?
        fi
        if [[ -s $source_status_file ]]; then
            IFS= read -r source_self_status <"$source_status_file" || source_self_status=''
            [[ $source_self_status =~ ^[0-9]+$ ]] || source_self_status=''
        fi
        [[ -z $source_self_status ]] || source_exitcode=$source_self_status
    fi
    rootpxe_task_log_append "PXEOS_STAGE=restore target=$rootpxe_restore_read_target source_exitcode=${source_self_status:-${source_cleanup_exitcode:-$source_exitcode}}" >/dev/null 2>&1 || true
    if [[ $exitcode -ne 0 ]]; then
        rootpxe_write_image_fail "PXEOS_STAGE=restore CODE=RESTORE_PIPELINE_FAILED REASON=image_decoder_or_writer_failed"
    fi
    if [[ $progress_decoder -ne 0 ]]; then
        rootpxe_write_image_fail "PXEOS_STAGE=restore CODE=RESTORE_PROGRESS_FAILED REASON=partclone_stderr_decoder_failed"
    fi
    if [[ $source_exitcode -ne 0 ]]; then
        if declare -F rootpxe_storage_last_reason >/dev/null 2>&1; then
            storage_reason=$(rootpxe_storage_last_reason 2>/dev/null) || storage_reason=''
        fi
        rootpxe_write_image_fail "PXEOS_STAGE=restore CODE=RESTORE_SOURCE_FAILED REASON=${storage_reason:-image_transport_or_storage_reader_failed}"
    fi
    rm -rf /tmp/pigz1 "$source_status_file" >/dev/null 2>&1
}
# Gets the valid restore parts. They're only
#    valid if the partition data exists for
#    the partitions on the server
#
# $1 = Disk  (e.g. /dev/sdb)
# $2 = Disk number  (e.g. 1)
# $3 = ImagePath  (e.g. /net/foo)
getValidRestorePartitions() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local setrestoreparts="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local valid_parts=""
    local parts=""
    local part=""
    local imgpart=""
    local part_number=0
    getPartitions "$disk"
    for part in $parts; do
        imgpart=""
        getPartitionNumber "$part"
        [[ $imgPartitionType != all && $imgPartitionType != $part_number ]] && continue
        case $osid in
            [1-2])
                [[ ! -f $imagePath ]] && imgpart="$imagePath/d${disk_number}p${part_number}.img" || imgpart="$imagePath"
                ;;
            *)
                imgpart="$imagePath/d${disk_number}p${part_number}.img"
                ;;
        esac
        ls $imgpart >/dev/null 2>&1
        [[ $? -eq 0 ]] && valid_parts="$valid_parts $part"
    done
    [[ -z $setrestoreparts ]] && restoreparts=$(echo $valid_parts | uniq | sort -V) || restoreparts="$(echo $setrestoreparts | uniq | sort -V)"
}
# Makes all swap partitions and sets uuid's in linux setups
#
# $1 = Disk  (e.g. /dev/sdb)
# $2 = Disk number  (e.g. 1)
# $3 = ImagePath  (e.g. /net/foo)
# $4 = ImagePartitionType  (e.g. all, mbr, 1, 2, 3, etc.)
makeAllSwapSystems() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local imgPartitionType="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No image partition type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local swapuuidfilename="" swap_uuid=""
    swapUUIDFileName "$imagePath" "$disk_number"
    [[ -r "$swapuuidfilename" ]] || return
    local parts=""
    local part=""
    local part_number=0
    getPartitions "$disk"
    for part in $parts; do
        getPartitionNumber "$part"
        [[ $imgPartitionType == all || $imgPartitionType -eq $part_number ]] || continue
        # The capture UUID file identifies actual swap members.  Only publish
        # metadata completion after makeSwapSystem has recreated that member.
        swap_uuid=$(awk -v number="$part_number" '$1 == number || $1 == "a" number { print $2; exit }' "$swapuuidfilename")
        [[ -n $swap_uuid ]] || continue
        makeSwapSystem "$swapuuidfilename" "$part"
        rootpxe_partition_progress_item "d${disk_number}:p${part_number}" completed - "交换分区已重建"
    done
    runPartprobe "$disk"
}
# Find the one deployed Windows system volume before making any hostname
# change.  Recovery partitions can also be NTFS, so filesystem type alone is
# unsafe.  A case-insensitive SYSTEM hive path proves a Windows installation;
# this does not search for arbitrary unattend files.  Return 10 for no candidate and 11
# for ambiguity so callers report a stable failure reason.
rootpxe_find_windows_system_partition() {
    local disk="$1" part candidate="" candidate_count=0
    [[ -n $disk ]] || return 10
    mkdir -p /ntfs || return 10
    getPartitions "$disk"
    for part in $parts; do
        fsTypeSetting "$part"
        [[ $fstype == ntfs ]] || continue
        if mountpoint -q /ntfs 2>/dev/null; then
            umount /ntfs >/dev/null 2>&1 || return 12
        fi
        rootpxe_run_logged_typed_native ntfs-mount.log "$part" ntfs-3g -o ro "$part" /ntfs || continue
        if rootpxe_resolve_windows_system_hive /ntfs >/dev/null; then
            candidate="$part"
            ((candidate_count++))
        fi
        umount /ntfs >/dev/null 2>&1 || return 12
    done
    case $candidate_count in
        1) printf '%s\n' "$candidate"; return 0 ;;
        0) return 10 ;;
        *) return 11 ;;
    esac
}

# Returns whether a filesystem type can safely be probed as a Linux root.
# Probe only known local Linux filesystem types; never fall back to mount -t
# auto, which could make an arbitrary target partition look like a root.
rootpxe_linux_root_fstype_supported() {
    case $1 in
        ext2|ext3|ext4|xfs|btrfs|f2fs) return 0 ;;
        *) return 1 ;;
    esac
}

rootpxe_linux_btrfs_subvolid_valid() {
    [[ $1 =~ ^[1-9][0-9]*$ ]]
}

rootpxe_linux_btrfs_default_subvolid() {
    local mountpoint="$1" output subvolid
    output=$(btrfs subvolume get-default "$mountpoint" 2>/dev/null) || return 1
    subvolid=$(awk '$1 == "ID" && $2 ~ /^[1-9][0-9]*$/ { print $2; exit }' <<<"$output")
    rootpxe_linux_btrfs_subvolid_valid "$subvolid" || return 1
    printf '%s\n' "$subvolid"
}

rootpxe_linux_btrfs_subvolume_ids() {
    local device="$1" mountpoint=/linuxroot options rows parsed subvolids
    [[ -z ${rootpxe_linux_probe_mountpoint:-} ]] || mountpoint="$rootpxe_linux_probe_mountpoint"
    mkdir -p "$mountpoint" || return 3
    if mountpoint -q "$mountpoint" 2>/dev/null; then
        [[ -z ${rootpxe_linux_probe_mountpoint:-} ]] || return 2
        umount "$mountpoint" >/dev/null 2>&1 || return 2
    fi
    options=$(rootpxe_linux_mount_options ro btrfs) || return 3
    rootpxe_run_logged_typed_native linux-probe.log "$device" mount -t btrfs -o "$options" "$device" "$mountpoint" || return 3
    rows=$(mktemp /tmp/rootpxe-linux-btrfs-subvolumes.XXXXXX) || { umount "$mountpoint" >/dev/null 2>&1 || return 2; return 3; }
    btrfs subvolume list "$mountpoint" >"$rows" 2>/dev/null || { rm -f -- "$rows"; umount "$mountpoint" >/dev/null 2>&1 || return 2; return 3; }
    parsed=$(mktemp /tmp/rootpxe-linux-btrfs-subvolumes-parsed.XXXXXX) || { rm -f -- "$rows"; umount "$mountpoint" >/dev/null 2>&1 || return 2; return 3; }
    awk '
        NF == 0 { next }
        $1 == "ID" && $2 ~ /^[1-9][0-9]*$/ { print $2; next }
        { exit 1 }
    ' "$rows" >"$parsed" || { rm -f -- "$rows" "$parsed"; umount "$mountpoint" >/dev/null 2>&1 || return 2; return 3; }
    subvolids=$(sort -un "$parsed") || { rm -f -- "$rows" "$parsed"; umount "$mountpoint" >/dev/null 2>&1 || return 2; return 3; }
    rm -f -- "$rows" "$parsed"
    umount "$mountpoint" >/dev/null 2>&1 || return 2
    [[ -n $subvolids ]] || return 1
    printf '%s\n' "$subvolids"
}

rootpxe_linux_mount_options() {
    local mode="$1" fstype="$2" subvolid="${3:-}" options
    case $fstype in
        xfs) if [[ $mode == ro ]]; then printf 'ro,nouuid,norecovery'; else printf '%s,nouuid' "$mode"; fi ;;
        ext3|ext4) if [[ $mode == ro ]]; then printf 'ro,noload'; else printf '%s' "$mode"; fi ;;
        btrfs)
            [[ -z $subvolid ]] || rootpxe_linux_btrfs_subvolid_valid "$subvolid" || return 1
            if [[ $mode == ro ]]; then options=ro,nologreplay; else options=rw; fi
            [[ -z $subvolid ]] || options="$options,subvolid=$subvolid"
            printf '%s' "$options"
            ;;
        *) printf '%s' "$mode" ;;
    esac
}

rootpxe_linux_probe_root_candidate() {
    local device="$1" fstype="$2" vg_name="${3:-}" vg_uuid="${4:-}" subvolid="${5:-}" mountpoint=/linuxroot options candidate=""
    [[ -z ${rootpxe_linux_probe_mountpoint:-} ]] || mountpoint="$rootpxe_linux_probe_mountpoint"
    rootpxe_linux_root_fstype_supported "$fstype" || return 1
    mkdir -p "$mountpoint" || { [[ -z ${rootpxe_linux_probe_mountpoint:-} ]] && return 1; return 3; }
    if mountpoint -q "$mountpoint" 2>/dev/null; then
        [[ -z ${rootpxe_linux_probe_mountpoint:-} ]] || return 2
        umount "$mountpoint" >/dev/null 2>&1 || return 2
    fi
    options=$(rootpxe_linux_mount_options ro "$fstype" "$subvolid") || { [[ $fstype == btrfs || -n ${rootpxe_linux_probe_mountpoint:-} ]] && return 3; return 1; }
    rootpxe_run_logged_typed_native linux-probe.log "$device" mount -t "$fstype" -o "$options" "$device" "$mountpoint" || { [[ $fstype == btrfs || -n ${rootpxe_linux_probe_mountpoint:-} ]] && return 3; return 1; }
    local marker_result=1 marker_rc=0
    if [[ -d "$mountpoint/etc" && ! -L "$mountpoint/etc" ]]; then
        if [[ -n ${rootpxe_linux_probe_mountpoint:-} && -n ${rootpxe_cloud_init_probe_disk:-} ]]; then
            if rootpxe_cloud_init_probe_root_marker "$mountpoint"; then marker_result=0
            else
                marker_rc=$?
                if [[ $marker_rc -ne 1 ]]; then umount "$mountpoint" >/dev/null 2>&1 || return 2; return 3; fi
            fi
        else
            rootpxe_linux_has_safe_root_structure "$mountpoint" && marker_result=0
        fi
    fi
    if [[ $marker_result -eq 0 ]]; then
        if [[ $fstype == btrfs && -z $subvolid ]]; then
            subvolid=$(rootpxe_linux_btrfs_default_subvolid "$mountpoint") || { umount "$mountpoint" >/dev/null 2>&1 || return 2; return 3; }
        fi
        candidate="$device|$fstype|$vg_name|$vg_uuid|$subvolid"
    fi
    umount "$mountpoint" >/dev/null 2>&1 || return 2
    [[ -n $candidate ]] || return 1
    printf '%s\n' "$candidate"
}

rootpxe_linux_validate_vg_target_pvs() {
    local disk="$1" vg_uuid="$2" pv pvs_json all_pvs target_part pv_on_target
    local authorized_disk permitted_parts="" canonical_pv canonical_part
    if [[ -n ${rootpxe_cloud_init_allowed_disks:-} ]]; then
        for authorized_disk in $rootpxe_cloud_init_allowed_disks; do
            rootpxe_verify_disk_permit_binding "$authorized_disk" deploy_write || return 1
            getPartitions "$authorized_disk"
            for target_part in ${parts:-}; do
                canonical_part=$(readlink -f -- "$target_part") || return 1
                permitted_parts+="$canonical_part"$'\n'
            done
        done
        parts=$permitted_parts
    else getPartitions "$disk"; fi
    [[ -n ${parts:-} ]] || return 1
    rootpxe_lvm_safe_identifier "$vg_uuid" || return 1
    pvs_json=$(rootpxe_lvm_native pvs --reportformat json -o pv_name,vg_uuid 2>/dev/null) || return 1
    rootpxe_lvm_json_jq -e '(.report|type == "array" and length == 1 and ((.[0].pv? // [])|type == "array") and all((.[0].pv? // [])[]; (.pv_name|type == "string") and (.vg_uuid|type == "string")))' <<<"$pvs_json" >/dev/null || return 1
    all_pvs=$(rootpxe_lvm_json_jq -r --arg uuid "$vg_uuid" '.report[0].pv[] | select(.vg_uuid == $uuid) | .pv_name' <<<"$pvs_json") || return 1
    [[ -n $all_pvs ]] || return 1
    for pv in $all_pvs; do
        pv=$(rootpxe_lvm_trim "$pv")
        if [[ -n ${rootpxe_cloud_init_allowed_disks:-} ]]; then pv=$(readlink -f -- "$pv") || return 1; fi
        pv_on_target=no
        while IFS= read -r target_part; do
            [[ -n $target_part && $pv == "$target_part" ]] || continue
            pv_on_target=yes
            break
        done <<<"${parts:-}"
        [[ $pv_on_target == yes ]] || return 1
    done
    return 0
}

rootpxe_linux_lvm_path_readable() { [[ -b $1 && -r $1 ]]; }
rootpxe_linux_lvs_for_vg_json() {
    local vg_name="$1" vg_uuid="$2" output="$3" lvs_json
    rootpxe_lvm_validate_vg_name "$vg_name" && rootpxe_lvm_safe_identifier "$vg_uuid" || return 1
    lvs_json=$(rootpxe_lvm_native lvs --reportformat json -o vg_name,vg_uuid,lv_name,lv_path,lv_active --select "vg_uuid=$vg_uuid" "$vg_name" 2>/dev/null) || return 1
    rootpxe_lvm_json_jq -e --arg name "$vg_name" --arg uuid "$vg_uuid" '(.report|type == "array" and length == 1 and ((.[0].lv? // [])|type == "array") and ((.[0].lv? // [])|length > 0) and all((.[0].lv? // [])[]; (.vg_name == $name) and (.vg_uuid == $uuid) and (.lv_name|type == "string") and (.lv_path|type == "string") and (.lv_active|type == "string")))' <<<"$lvs_json" >/dev/null || return 1
    rootpxe_lvm_json_jq -r '.report[0].lv[] | [.lv_name,.lv_path,.lv_active] | @tsv' <<<"$lvs_json" >"$output"
}

# Emits yes only when this function activated the UUID-selected VG.  An
# unknown or mixed LV activation state is rejected instead of guessing whether
# it is safe to deactivate later.
rootpxe_linux_activate_vg_if_needed() {
    local disk="$1" vg_name="$2" vg_uuid="$3" rows state count=0 inactive=0 active=0 lv_name lv_path
    rootpxe_linux_validate_vg_target_pvs "$disk" "$vg_uuid" || return 2
    rows=$(mktemp /tmp/rootpxe-linux-lvs.XXXXXX) || return 1
    rootpxe_linux_lvs_for_vg_json "$vg_name" "$vg_uuid" "$rows" || { rm -f -- "$rows"; return 1; }
    while IFS=$'\t' read -r lv_name lv_path state; do
        lv_name=$(rootpxe_lvm_trim "$lv_name"); lv_path=$(rootpxe_lvm_trim "$lv_path"); state=$(rootpxe_lvm_trim "$state")
        [[ -n $lv_name && -n $lv_path ]] || { rm -f -- "$rows"; return 1; }
        count=$((count + 1))
        case $state in ''|inactive) inactive=$((inactive + 1));; active) active=$((active + 1));; *) rm -f -- "$rows"; return 1;; esac
    done <"$rows"
    [[ $count -gt 0 ]] || { rm -f -- "$rows"; return 1; }
    if [[ $inactive -eq $count ]]; then
        if ! rootpxe_run_logged_typed_native linux-lvm.log "$vg_name" vgchange -ay --select "vg_uuid=$vg_uuid" "$vg_name"; then
            rootpxe_lvm_native vgchange -an --select "vg_uuid=$vg_uuid" "$vg_name" >/dev/null 2>&1 || true
            rm -f -- "$rows"
            return 1
        fi
        : >"$rows"
        rootpxe_linux_lvs_for_vg_json "$vg_name" "$vg_uuid" "$rows" || { rootpxe_lvm_native vgchange -an --select "vg_uuid=$vg_uuid" "$vg_name" >/dev/null 2>&1 || true; rm -f -- "$rows"; return 1; }
        count=0
        while IFS=$'\t' read -r lv_name lv_path state; do
            lv_name=$(rootpxe_lvm_trim "$lv_name"); lv_path=$(rootpxe_lvm_trim "$lv_path"); state=$(rootpxe_lvm_trim "$state")
            [[ $state == active ]] && rootpxe_linux_lvm_path_readable "$lv_path" || { rootpxe_lvm_native vgchange -an --select "vg_uuid=$vg_uuid" "$vg_name" >/dev/null 2>&1 || true; rm -f -- "$rows"; return 1; }
            count=$((count + 1))
        done <"$rows"
        [[ $count -gt 0 ]] || { rootpxe_lvm_native vgchange -an --select "vg_uuid=$vg_uuid" "$vg_name" >/dev/null 2>&1 || true; rm -f -- "$rows"; return 1; }
        rm -f -- "$rows"
        printf '%s\n' yes
    elif [[ $active -eq $count ]]; then
        rm -f -- "$rows"
        printf '%s\n' no
    else
        rm -f -- "$rows"
        return 1
    fi
}

rootpxe_linux_cleanup_selected_vg() {
    local vg_name="$1" vg_uuid="$2" activated="$3"
    [[ $activated == yes && -n $vg_name && -n $vg_uuid ]] || return 0
    rootpxe_lvm_native vgchange -an --select "vg_uuid=$vg_uuid" "$vg_name" >/dev/null 2>&1
}

# Finds exactly one Linux root filesystem belonging to the target disk.  For
# LVM, all PVs of a VG must be target-disk partitions and the VG UUID is used
# for selection, so a same-name or cross-disk VG cannot be activated blindly.
# Return 20=no root, 21=ambiguous root, 22=only cross-disk LVM candidates,
# 23=LVM activation/state failure, 24=filesystem probe failure.  Do not
# report an activation failure as a cross-disk topology violation.
rootpxe_find_linux_root_filesystem() {
    local disk="$1" part fs candidate pv vg_name vg_uuid activation lvs_output lv pvs_json lvs_rows pv_rows subvolid probe_rc enum_rc subvolids
    local rootpxe_linux_probe_mountpoint="${2:-}"
    local target_parts="" lvm_parts="" seen_vgs="" activated_vgs="" candidates="" cross_disk_lvm=0 lvm_activation_failed=0 probe_failed=0 rc=20
    [[ -n $disk ]] || return 20
    getPartitions "$disk"
    [[ -n ${parts:-} ]] || return 20
    for part in $parts; do
        target_parts="$target_parts $part"
        # fsTypeSetting returns PXEOS/Partclone handler names (for example,
        # ext2/3/4 become extfs), which are not mount filesystem types.  Root
        # discovery must retain blkid's physical type and only inspect PVs.
        fs=$(blkid -p -o value -s TYPE "$part" 2>/dev/null) || continue
        case $fs in
            LVM2_member)
                lvm_parts="$lvm_parts $part"
                ;;
            btrfs)
                candidate=$(rootpxe_linux_probe_root_candidate "$part" "$fs")
                probe_rc=$?
                if [[ $probe_rc -eq 0 ]]; then
                    if [[ -n ${rootpxe_cloud_init_probe_disk:-} ]]; then probe_failed=1; continue; fi
                    candidates="$candidates $candidate"
                    continue
                fi
                if [[ $probe_rc -ne 1 ]]; then probe_failed=1; continue; fi
                subvolids=$(rootpxe_linux_btrfs_subvolume_ids "$part")
                enum_rc=$?
                if [[ $enum_rc -eq 2 || $enum_rc -eq 3 ]]; then probe_failed=1; continue; fi
                [[ $enum_rc -eq 0 ]] || continue
                while IFS= read -r subvolid; do
                    rootpxe_linux_btrfs_subvolid_valid "$subvolid" || continue
                    candidate=$(rootpxe_linux_probe_root_candidate "$part" "$fs" "" "" "$subvolid")
                    probe_rc=$?
                    if [[ $probe_rc -ne 0 && $probe_rc -ne 1 ]]; then probe_failed=1; continue; fi
                    [[ $probe_rc -eq 0 ]] || continue
                    if [[ -n ${rootpxe_cloud_init_probe_disk:-} ]]; then probe_failed=1; continue; fi
                    candidates="$candidates $candidate"
                done <<<"$subvolids"
                ;;
            *)
                candidate=$(rootpxe_linux_probe_root_candidate "$part" "$fs")
                probe_rc=$?
                if [[ $probe_rc -ne 0 && $probe_rc -ne 1 ]]; then probe_failed=1; continue; fi
                [[ $probe_rc -eq 0 ]] || continue
                if [[ -n ${rootpxe_cloud_init_probe_disk:-} && $fs == f2fs ]]; then probe_failed=1; continue; fi
                candidates="$candidates $candidate"
                ;;
        esac
    done
    for part in $lvm_parts; do
        pvs_json=$(rootpxe_lvm_native pvs --reportformat json -o pv_name,vg_name,vg_uuid "$part" 2>/dev/null) || { lvm_activation_failed=1; continue; }
        rootpxe_lvm_json_jq -e '(.report|type == "array" and length == 1 and ((.[0].pv? // [])|type == "array") and all((.[0].pv? // [])[]; (.pv_name|type == "string") and (.vg_name|type == "string") and (.vg_uuid|type == "string")))' <<<"$pvs_json" >/dev/null || { lvm_activation_failed=1; continue; }
        pv_rows=$(mktemp /tmp/rootpxe-linux-pvs.XXXXXX) || { lvm_activation_failed=1; continue; }
        if ! rootpxe_lvm_json_jq -r --arg part "$part" '.report[0].pv[] | select(.pv_name == $part) | [.pv_name,.vg_name,.vg_uuid] | @tsv' <<<"$pvs_json" >"$pv_rows"; then
            rm -f -- "$pv_rows"; lvm_activation_failed=1; continue
        fi
        while IFS=$'\t' read -r pv vg_name vg_uuid; do
            pv=$(rootpxe_lvm_trim "$pv"); vg_name=$(rootpxe_lvm_trim "$vg_name"); vg_uuid=$(rootpxe_lvm_trim "$vg_uuid")
            [[ -n $pv && -n $vg_name && -n $vg_uuid ]] || continue
            [[ $pv == "$part" ]] || continue
            case " $seen_vgs " in *" $vg_uuid "*) continue ;; esac
            seen_vgs="$seen_vgs $vg_uuid"
            activation=$(rootpxe_linux_activate_vg_if_needed "$disk" "$vg_name" "$vg_uuid")
            case $? in
                0) ;;
                2) cross_disk_lvm=1; continue ;;
                *) lvm_activation_failed=1; continue ;;
            esac
            [[ $activation == yes ]] && activated_vgs="$activated_vgs $vg_name|$vg_uuid"
            lvs_rows=$(mktemp /tmp/rootpxe-linux-rootlvs.XXXXXX) || { lvm_activation_failed=1; continue; }
            rootpxe_linux_lvs_for_vg_json "$vg_name" "$vg_uuid" "$lvs_rows" || { rm -f -- "$lvs_rows"; lvm_activation_failed=1; continue; }
            while IFS=$'\t' read -r _lv_name lv _lv_active; do
                lv=$(rootpxe_lvm_trim "$lv")
                [[ -n $lv ]] || { lvm_activation_failed=1; continue; }
                fs=$(blkid -p -o value -s TYPE "$lv" 2>/dev/null) || continue
                if [[ $fs == btrfs ]]; then
                    candidate=$(rootpxe_linux_probe_root_candidate "$lv" "$fs" "$vg_name" "$vg_uuid")
                    probe_rc=$?
                    if [[ $probe_rc -eq 0 ]]; then
                        candidates="$candidates $candidate"
                        continue
                    fi
                    if [[ $probe_rc -ne 1 ]]; then probe_failed=1; continue; fi
                    subvolids=$(rootpxe_linux_btrfs_subvolume_ids "$lv")
                    enum_rc=$?
                    if [[ $enum_rc -eq 2 || $enum_rc -eq 3 ]]; then probe_failed=1; continue; fi
                    [[ $enum_rc -eq 0 ]] || continue
                    while IFS= read -r subvolid; do
                        rootpxe_linux_btrfs_subvolid_valid "$subvolid" || continue
                        candidate=$(rootpxe_linux_probe_root_candidate "$lv" "$fs" "$vg_name" "$vg_uuid" "$subvolid")
                        probe_rc=$?
                        if [[ $probe_rc -ne 0 && $probe_rc -ne 1 ]]; then probe_failed=1; continue; fi
                        [[ $probe_rc -eq 0 ]] || continue
                        candidates="$candidates $candidate"
                    done <<<"$subvolids"
                else
                    candidate=$(rootpxe_linux_probe_root_candidate "$lv" "$fs" "$vg_name" "$vg_uuid")
                    probe_rc=$?
                    if [[ $probe_rc -ne 0 && $probe_rc -ne 1 ]]; then probe_failed=1; continue; fi
                    [[ $probe_rc -eq 0 ]] || continue
                    candidates="$candidates $candidate"
                fi
            done <"$lvs_rows"
            rm -f -- "$lvs_rows"
        done <"$pv_rows"
        rm -f -- "$pv_rows"
    done
    local candidate_count=0 final_candidate="" activation
    for candidate in $candidates; do
        candidate_count=$((candidate_count + 1))
        final_candidate="$candidate"
    done
    if [[ $probe_failed -eq 1 ]]; then
        rc=24
    else
        case $candidate_count in
            1) rc=0 ;;
            0)
                if [[ $cross_disk_lvm -eq 1 ]]; then rc=22
                elif [[ $lvm_activation_failed -eq 1 ]]; then rc=23
                else rc=20
                fi
                ;;
            *) rc=21 ;;
        esac
    fi
    for activation in $activated_vgs; do
        vg_name=${activation%%|*}
        vg_uuid=${activation#*|}
        if ! rootpxe_lvm_native vgchange -an --select "vg_uuid=$vg_uuid" "$vg_name" >/dev/null 2>&1; then
            [[ -z $rootpxe_linux_probe_mountpoint ]] || rc=23
        fi
    done
    [[ $rc -eq 0 ]] && printf '%s\n' "$final_candidate"
    return $rc
}

rootpxe_apply_hostname_for_disk() {
    case ${osid:-} in
        50)
            [[ ${changeHostname:-false} == true ]] || return 0
            rootpxe_cloud_init_policy_enabled && return 0
            rootpxe_apply_linux_hostname_for_targets ${disks:-${1:-}}
            ;;
        [1-2]|4|[5-7]|9|10|11) rootpxe_apply_windows_hostname_for_disk ${disks:-${1:-}} ;;
        *) return 0 ;;
    esac
}

rootpxe_apply_windows_hostname_for_disk() {
    local disk part found_part="" found_count=0 rc
    for disk in "$@"; do
        [[ -n $disk ]] || continue
        if [[ -n ${rootpxe_disk_permit_disk_map_file:-} ]]; then
            rootpxe_verify_disk_permit_binding "$disk" deploy_write || handleError "PXEOS_STAGE=customizing_hostname CODE=WINDOWS_SYSTEM_PARTITION_PROBE_FAILED"
        fi
        part=$(rootpxe_find_windows_system_partition "$disk")
        rc=$?
        case $rc in
            0) found_part="$part"; found_count=$((found_count + 1)) ;;
            10) ;;
            11) handleError "PXEOS_STAGE=customizing_hostname CODE=WINDOWS_SYSTEM_PARTITION_AMBIGUOUS" ;;
            *) handleError "PXEOS_STAGE=customizing_hostname CODE=WINDOWS_SYSTEM_PARTITION_PROBE_FAILED" ;;
        esac
    done
    case $found_count in
        1) rootpxe_apply_windows_hostname "$found_part" ;;
        0) handleError "PXEOS_STAGE=customizing_hostname CODE=WINDOWS_SYSTEM_PARTITION_NOT_FOUND" ;;
        *) handleError "PXEOS_STAGE=customizing_hostname CODE=WINDOWS_SYSTEM_PARTITION_AMBIGUOUS" ;;
    esac
}

# v2 Windows hostname path.  `reged` remains the sole writer; the native
# helper only selects real ControlSet values and verifies all written values.
rootpxe_change_hostname_registry() {
    local part="$1" hive hostname controls control script rc inspected paths key expected_paths=0
    local -a path_components
    rootpxe_initialization_failure_reason=windows_hostname_hive_inspection_failed
    [[ ${changeHostname:-false} == true && -n ${hostName:-} ]] || return 1
    hive=$(rootpxe_resolve_windows_system_hive /ntfs) || return 1
    hostname="$hostName"
    # Do not lose the inspector exit status through process substitution.
    inspected=$(rootpxe-offline-identities windows-hostname-inspect "$hive") || return 1
    mapfile -t controls <<<"$inspected"
    [[ ${#controls[@]} -gt 0 ]] || return 1
    paths=$(rootpxe-offline-identities windows-hostname-write-paths "$hive") || return 1
    mapfile -t paths <<<"$paths"
    expected_paths=$((${#controls[@]} * 3))
    [[ ${#paths[@]} -eq $expected_paths ]] || return 1
    script=$(mktemp /tmp/rootpxe-reged-hostname.XXXXXX) || return 1
    chmod 0600 "$script" || { rm -f -- "$script"; return 1; }
    for key in "${paths[@]}"; do
        # The native helper only emits existing hive names.  Keep a second
        # shell-side structural check before interpolating any path in reged.
        IFS='\\' read -r -a path_components <<<"${key#\\}"
        [[ ${key:0:1} == $'\\' && ${key:1:1} != $'\\' && ${#path_components[@]} -eq 5 && ${path_components[0],,} =~ ^controlset[0-9]{3}$ ]] || { rm -f -- "$script"; return 1; }
        if [[ ${path_components[1],,} == services && ${path_components[2],,} == tcpip && ${path_components[3],,} == parameters ]]; then
            [[ ${path_components[4],,} == hostname || ${path_components[4],,} == 'nv hostname' ]] || { rm -f -- "$script"; return 1; }
        elif [[ ${path_components[1],,} == control && ${path_components[2],,} == computername && ${path_components[3],,} == computername && ${path_components[4],,} == computername ]]; then
            :
        else
            rm -f -- "$script"; return 1
        fi
        printf 'ed %s\n%s\n' "$key" "$hostname" >>"$script" || { rm -f -- "$script"; return 1; }
    done
    printf 'q\ny\n' >>"$script" || { rm -f -- "$script"; return 1; }
    rc=0
    reged -e "$hive" <"$script" >/dev/null 2>&1 || rc=$?
    rm -f -- "$script"
    # reged returns 0, 1, or 2 after an interactive hive edit depending on
    # whether data was changed.  The native read-only verifier is the actual
    # success condition and rejects every incomplete write.
    rootpxe_initialization_failure_reason=windows_hostname_registry_write_failed
    [[ $rc -ge 0 && $rc -le 2 ]] || return 1
    rootpxe_initialization_failure_reason=windows_hostname_readback_failed
    rootpxe-offline-identities windows-hostname-verify "$hive" "$hostname" || return 1
    unset rootpxe_initialization_failure_reason
}

rootpxe_validate_windows_hostname() {
    local value="$1"
    [[ $value =~ ^[A-Za-z0-9-]{1,15}$ && $value != -* && $value != *- && ! $value =~ ^[0-9]+$ ]]
}

rootpxe_resolve_casefold_directory() {
    local parent="$1" expected="$2" candidate name
    local -a matches=()
    [[ $parent == /* && -d $parent && ! -L $parent && -n $expected ]] || return 1
    for candidate in "$parent"/*; do
        [[ -e $candidate || -L $candidate ]] || continue
        name=${candidate##*/}
        [[ ${name,,} == ${expected,,} ]] || continue
        [[ -d $candidate && ! -L $candidate ]] || return 1
        matches+=("$candidate")
    done
    [[ ${#matches[@]} -eq 1 ]] || return 1
    printf '%s\n' "${matches[0]}"
}

rootpxe_resolve_casefold_file() {
    local parent="$1" expected="$2" candidate name
    local -a matches=()
    [[ $parent == /* && -d $parent && ! -L $parent && -n $expected ]] || return 1
    for candidate in "$parent"/*; do
        [[ -e $candidate || -L $candidate ]] || continue
        name=${candidate##*/}
        [[ ${name,,} == ${expected,,} ]] || continue
        [[ -f $candidate && ! -L $candidate ]] || return 1
        matches+=("$candidate")
    done
    [[ ${#matches[@]} -eq 1 ]] || return 1
    printf '%s\n' "${matches[0]}"
}

rootpxe_resolve_windows_system_hive() {
    local parent="$1" component
    for component in Windows System32 config; do
        parent=$(rootpxe_resolve_casefold_directory "$parent" "$component") || return 1
    done
    rootpxe_resolve_casefold_file "$parent" SYSTEM
}

rootpxe_resolve_windows_sysprep_unattend_path() {
    local root="$1" parent component candidate name
    local -a matches=()
    [[ $root == /* && -d $root && ! -L $root ]] || return 1
    parent=$root
    for component in Windows System32 Sysprep; do
        parent=$(rootpxe_resolve_casefold_directory "$parent" "$component") || return 1
    done
    for candidate in "$parent"/*; do
        [[ -e $candidate || -L $candidate ]] || continue
        name=${candidate##*/}
        [[ ${name,,} == unattend.xml ]] || continue
        [[ -f $candidate && ! -L $candidate ]] || return 1
        matches+=("$candidate")
    done
    case ${#matches[@]} in
        0) printf '%s/unattend.xml\n' "$parent" ;;
        1) printf '%s\n' "${matches[0]}" ;;
        *) return 1 ;;
    esac
}

rootpxe_apply_windows_hostname() {
    local part="$1" sysprep=0 xml_path source_xml xml_tmp expected_hash actual_hash
    rootpxe_initialization_failure_reason=windows_hostname_invalid
    [[ -r ${deploymentIdentityPolicyFile:-} ]] && jq -e '.systemIdentity.sysprep == true' "$deploymentIdentityPolicyFile" >/dev/null 2>&1 && sysprep=1
    [[ $sysprep -eq 1 || ${changeHostname:-false} != true ]] || rootpxe_validate_windows_hostname "${hostName:-}" || return 1
    [[ ${changeHostname:-false} == true || $sysprep -eq 1 ]] || return 0
    if [[ $sysprep -eq 1 ]]; then
        rootpxe_deployment_identity_hostname_result=false
        rootpxe_deployment_identity_sysprep_result=false
        rootpxe_initialization_failure_reason=windows_sysprep_private_config_unavailable
        source_xml="${rootpxe_deployment_initialization_private_file:-}"
        [[ -r $source_xml && ! -L $source_xml ]] || return 1
    fi
    rootpxe_stage customizing_hostname "code=WINDOWS_INITIALIZATION_STARTED"
    rootpxe_initialization_failure_reason=windows_system_mount_failed
    [[ ! -L /ntfs ]] || return 1
    mkdir -p /ntfs || return 1
    [[ -d /ntfs && ! -L /ntfs ]] || return 1
    if mountpoint -q /ntfs 2>/dev/null; then
        umount /ntfs >/dev/null 2>&1 || return 1
    fi
    local ntfs_mounted=no prev_trap_hup prev_trap_int prev_trap_term
    prev_trap_hup=$(trap -p HUP)
    prev_trap_int=$(trap -p INT)
    prev_trap_term=$(trap -p TERM)
    rootpxe_windows_init_cleanup_signal() {
        [[ -z ${xml_tmp:-} ]] || rm -f -- "$xml_tmp"
        [[ $ntfs_mounted != yes ]] || umount /ntfs >/dev/null 2>&1 || true
        exit 143
    }
    rootpxe_windows_init_restore_one_trap() {
        local sig="$1" entry="$2" sq="'" esc="'\\''" action
        if [[ -z $entry ]]; then
            trap - "$sig"
        elif [[ $entry == "trap -- ${sq}"*"${sq} "* ]]; then
            action=${entry#"trap -- ${sq}"}
            action=${action%"${sq} "*}
            action=${action//"$esc"/"$sq"}
            trap -- "$action" "$sig"
        elif [[ $entry == "trap -- "* ]]; then
            action=${entry#"trap -- "}
            action=${action% *}
            trap -- "$action" "$sig"
        else
            trap - "$sig"
        fi
    }
    rootpxe_windows_init_restore_traps() {
        rootpxe_windows_init_restore_one_trap HUP "$prev_trap_hup"
        rootpxe_windows_init_restore_one_trap INT "$prev_trap_int"
        rootpxe_windows_init_restore_one_trap TERM "$prev_trap_term"
    }
    trap rootpxe_windows_init_cleanup_signal HUP INT TERM
    rootpxe_run_logged_typed_native ntfs-mount.log "$part" ntfs-3g -o remove_hiberfile,rw "$part" /ntfs || { rootpxe_windows_init_restore_traps; return 1; }
    ntfs_mounted=yes
    if [[ ${changeHostname:-false} == true && $sysprep -eq 0 ]]; then
        rootpxe_change_hostname_registry "$part" || { umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        rootpxe_deployment_identity_hostname_result=true
    fi
    if [[ $sysprep -eq 1 ]]; then
        rootpxe_initialization_failure_reason=windows_sysprep_path_unsafe_or_ambiguous
        xml_path=$(rootpxe_resolve_windows_sysprep_unattend_path /ntfs) || { umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        rootpxe_initialization_failure_reason=windows_sysprep_xml_write_or_verify_failed
        [[ -d ${xml_path%/*} && ! -L ${xml_path%/*} && ( ! -e $xml_path || ( -f $xml_path && ! -L $xml_path ) ) ]] || { umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        xml_tmp=$(mktemp "${xml_path%/*}/.unattend.rootpxe.XXXXXX") || { umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        chmod 0600 "$xml_tmp" && jq -j '.unattendXml' "$source_xml" >"$xml_tmp" || { rm -f -- "$xml_tmp"; umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        command -v xml >/dev/null 2>&1 && xml val -w "$xml_tmp" >/dev/null 2>&1 || { rm -f -- "$xml_tmp"; umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        expected_hash=$(sha256sum "$xml_tmp" 2>/dev/null | awk '{print $1}') || { rm -f -- "$xml_tmp"; umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        [[ $expected_hash =~ ^[0-9a-fA-F]{64}$ ]] || { rm -f -- "$xml_tmp"; umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        mv -f -- "$xml_tmp" "$xml_path" || { rm -f -- "$xml_tmp"; umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        xml_tmp=""
        actual_hash=$(sha256sum "$xml_path" 2>/dev/null | awk '{print $1}') || { umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
        [[ $actual_hash == "$expected_hash" ]] || { umount /ntfs >/dev/null 2>&1 || true; rootpxe_windows_init_restore_traps; return 1; }
    fi
    rootpxe_initialization_failure_reason=windows_system_unmount_failed
    umount /ntfs >/dev/null 2>&1 || { rootpxe_windows_init_restore_traps; return 1; }
    ntfs_mounted=no
    rootpxe_windows_init_restore_traps
    [[ $sysprep -ne 1 ]] || rootpxe_deployment_identity_sysprep_result=true
    unset rootpxe_initialization_failure_reason
    rootpxe_stage customizing_hostname "code=WINDOWS_INITIALIZATION_COMPLETE"
}

# Fixes windows 7/8 boot, though may need
#    to be updated to only impact windows 7
#    in which case we need a more dynamic method
#
# $1 is the partition
fixWin7boot() {
    local part="$1" boot bcd backup replacement=""
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ $osid != [5-7] ]] && return
    local fstype=""
    fsTypeSetting "$part"
    [[ $fstype != ntfs ]] && return
    dots "Mounting partition"
    if [[ ! -d /bcdstore ]]; then
        mkdir -p /bcdstore >/dev/null 2>&1
        case $? in
            0)
                ;;
            *)
                echo "Failed"
                debugPause
                    handleError "Could not create mount location (${FUNCNAME[0]})\n    Args Passed: $*"
                ;;
        esac
    fi
    rootpxe_run_logged_typed_native ntfs-mount.log "$part" ntfs-3g -o remove_hiberfile,rw $part /bcdstore
    case $? in
        0)
            echo "Done"
            debugPause
            ;;
        *)
            echo "Failed"
            debugPause
                    handleError "Could not mount $part (${FUNCNAME[0]})\n    Args Passed: $*"
            ;;
    esac
    if ! boot=$(rootpxe_resolve_casefold_directory /bcdstore Boot) || ! bcd=$(rootpxe_resolve_casefold_file "$boot" BCD); then
        umount /bcdstore >/dev/null 2>&1
        return
    fi
    dots "Backing up and replacing BCD"
    backup="$boot/BCD.bak"
    replacement=$(mktemp "$boot/.BCD.rootpxe-new.XXXXXX") || {
        echo "Failed"; debugPause; umount /bcdstore >/dev/null 2>&1
        handleError "PXEOS_STAGE=restore CODE=BCD_REPLACE_FAILED REASON=unable_to_create_staged_replacement"; return 1
    }
    if ! cp /usr/share/pxeos/BCD "$replacement" >/dev/null 2>&1 || ! cmp -s /usr/share/pxeos/BCD "$replacement"; then
        rm -f -- "$replacement"
        echo "Failed"; debugPause; umount /bcdstore >/dev/null 2>&1
        handleError "PXEOS_STAGE=restore CODE=BCD_REPLACE_FAILED REASON=unable_to_stage_replacement"; return 1
    fi
    if ! cp "$bcd" "$backup" >/dev/null 2>&1 || ! cmp -s "$bcd" "$backup"; then
        rm -f -- "$replacement"; echo "Failed"; debugPause; umount /bcdstore >/dev/null 2>&1
        handleError "PXEOS_STAGE=restore CODE=BCD_REPLACE_FAILED REASON=unable_to_backup_original"; return 1
    fi
    if ! mv "$replacement" "$bcd" >/dev/null 2>&1; then
        rm -f -- "$replacement"
        echo "Failed"; debugPause; umount /bcdstore >/dev/null 2>&1
        handleError "PXEOS_STAGE=restore CODE=BCD_REPLACE_FAILED REASON=unable_to_activate_replacement"; return 1
    fi
    echo "Done"
    debugPause
    umount /bcdstore >/dev/null 2>&1
}
# Only removes the page file
#
# $1 is the device name of the windows system partition
removePageFile() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local fstype=""
    fsTypeSetting "$part"
    [[ ! $ignorepg -eq 1 ]] && return
    case $osid in
        [1-2]|4|[5-7]|9|10|11|50|51)
            case $fstype in
                ntfs)
                    dots "Mounting partition ($part)"
                    if [[ ! -d /ntfs ]]; then
                        mkdir -p /ntfs >/dev/null 2>&1
                        case $? in
                            0)
                                ;;
                            *)
                                echo "Failed"
                                debugPause
                                handleError "Could not create mount location (${FUNCNAME[0]})\n    Args Passed: $*"
                                ;;
                        esac
                    fi
                    umount /ntfs >/dev/null 2>&1
                    rootpxe_run_logged_typed_native ntfs-mount.log "$part" ntfs-3g -o remove_hiberfile,rw $part /ntfs
                    case $? in
                        0)
                            echo "Done"
                            debugPause
                            ;;
                        *)
                            echo "Failed"
                            debugPause
                                handleError "Could not mount $part (${FUNCNAME[0]})\n    Args Passed: $*"
                            ;;
                    esac
                    if [[ -f /ntfs/pagefile.sys ]]; then
                        dots "Removing page file"
                        rm -rf /ntfs/pagefile.sys >/dev/null 2>&1
                        case $? in
                            0)
                                echo "Done"
                                debugPause
                                ;;
                            *)
                                echo "Failed"
                                debugPause
                                rootpxe_console_message WARN 'Could not delete the page file.'
                                ;;
                        esac
                    fi
                    if [[ -f /ntfs/hiberfil.sys ]]; then
                        dots "Removing hibernate file"
                        rm -rf /ntfs/hiberfil.sys >/dev/null 2>&1
                        case $? in
                            0)
                                echo "Done"
                                debugPause
                                ;;
                            *)
                                echo "Failed"
                                debugPause
                                umount /ntfs >/dev/null 2>&1
                                rootpxe_console_message WARN 'Could not delete the hibernation file.'
                                ;;
                        esac
                    fi
                    umount /ntfs >/dev/null 2>&1
                    ;;
            esac
            ;;
    esac
}
# Sets OS mbr, as needed, and returns the Name
#    based on the OS id passed. The service controls which IDs are selectable
#    for new tasks; historical branches remain only to interpret an already
#    issued legacy task payload and do not extend the supported OS set.
#
# $1 the osid to determine the os and mbr
determineOS() {
    local osid="$1"
    [[ -z $osid ]] && handleError "No os id passed (${FUNCNAME[0]})\n   Args Passed: $*"
    case $osid in
        1)
            osname="Windows XP"
            mbrfile="/usr/share/pxeos/mbr/xp.mbr"
            ;;
        2)
            osname="Windows Vista / Server 2008"
            mbrfile="/usr/share/pxeos/mbr/vista.mbr"
            ;;
        3)
            osname="Windows 98"
            mbrfile=""
            ;;
        4)
            osname="Windows (Other)"
            mbrfile=""
            ;;
        5)
            osname="Windows 7 / Server 2008 R2"
            mbrfile="/usr/share/pxeos/mbr/win7.mbr"
            defaultpart2start="206848s"
            ;;
        6)
            osname="Windows 8 / Server 2012"
            mbrfile="/usr/share/pxeos/mbr/win8.mbr"
            defaultpart2start="718848s"
            ;;
        7)
            osname="Windows 8.1 / Server 2012 R2"
            mbrfile="/usr/share/pxeos/mbr/win8.mbr"
            defaultpart2start="718848s"
            ;;
        8)
            osname="Apple Mac OS"
            mbrfile=""
            ;;
        9)
            osname="Windows 10 / Server 2016、2019、2022"
            mbrfile=""
            ;;
        10)
            osname="Windows 11 / Server 2025"
            mbrfile=""
            ;;
        11)
            osname="Windows Server"
            mbrfile=""
            ;;
        50)
            osname="Linux"
            mbrfile=""
            ;;
        51)
            osname="Chromium OS"
            mbrfile=""
            ;;
        99)
            osname="Other"
            mbrfile=""
            ;;
        *)
            handleError "Invalid OS ID: $osid (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
}
# Converts the string (seconds) passed to human understanding
#
# $1 the seconds to convert
sec2string() {
    local T="$1"
    [[ -z $T ]] && handleError "No string passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local d=$((T/60/60/24))
    local H=$((T/60/60%24))
    local i=$((T/60%60))
    local s=$((T%60))
    if (( d > 0 )); then
        printf '%d day%s ' "$d" "$( (( d == 1 )) || printf s )"
    fi
    printf '%02d:%02d:%02d' "$H" "$i" "$s"
}
# Returns the disk based off the partition passed
#
# $1 is the partition to grab the disk from
getDiskFromPartition() {
    local part="$1"
    local israw="$2"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if [[ $israw -eq 1 ]]; then
        disk=$part
        return
    fi
    part=${part#/dev/}
    disk=$(readlink /sys/class/block/$part)
    disk=${disk%/*}
    disk=/dev/${disk##*/}
}
# Returns the number of the partition passed
#
# $1 is the partition to get the partition number for
getPartitionNumber() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    part_number=$(echo $part | grep -o '[0-9]*$')
}
# $1 is the partition to search for.
getPartitions() {
    local disk="$1"
    [[ -z $disk ]] && disk="$hd"
    [[ -z $disk ]] && handleError "No disk found (${FUNCNAME[0]})\n   Args Passed: $*"
    parts=$(lsblk -I 3,8,9,179,202,253,259 -lpno KNAME,TYPE $disk | awk '{if ($2 ~ /part/ || $2 ~ /md/) print $1}' | sort -V | uniq)
}
normalize() {
    local input="$*"

    # If no arguments, read from stdin
    if [[ $# -eq 0 ]]; then
        input=$(cat)
    fi

    echo $(trim "$input" | xargs | tr '[:upper:]' '[:lower:]')
}
resolve_path() {
    local input="$*"

    # If no arguments, read from stdin
    if [[ $# -eq 0 ]]; then
        input=$(cat)
    fi

    echo $(readlink -f "$input" 2>/dev/null || echo "$input")
}
# Gets the hard drive on the host
# Note: This function makes a best guess
getHardDisk() {
    hd=""
    disks=""
    pxeos-storage-probe check || return 75
    local rc
    rootpxe_select_hard_disks "$@" && pxeos-storage-probe check && return 0
    rc=$?
    hd=""
    disks=""
    return "$rc"
}

rootpxe_select_hard_disks() {
    # Get valid devices (filter out 0B disks) once, keeping lsblk enumeration order
    local devs include_majors="3,8,65,66,67,68,69,70,71,104,105,106,107,108,109,110,111,179,202,252,253,254,259"
    [[ ${mdraid:-} == true ]] && include_majors+=",9"
    devs=$(lsblk -dpno KNAME,SIZE -I "$include_majors" | awk -v allow_md="${mdraid:-}" '
        $2 != "0B" && $2 != "0" &&
        $1 !~ /^\/dev\/(dm-|mapper\/|loop|ram|zram|nbd|sr|fd)/ &&
        $1 !~ /^\/dev\/mmcblk[0-9]+boot[0-9]+$/ &&
        ($1 !~ /^\/dev\/md/ || allow_md == "true") &&
        !seen[$1]++ { print $1 }
    ')

    if [[ -n ${fdrive:-} && ( ${imgType:-} != mpa || ${type:-} != down ) ]]; then
        for spec in ${fdrive//,/ }; do
            local spec_resolved spec_normalized matched
            spec_resolved=$(resolve_path "$spec")
            spec_normalized=$(normalize "$spec")
            matched=0

            for dev in $devs; do
                local size uuid serial wwn
                size=$(blockdev --getsize64 "$dev" | normalize)
                uuid=$(blkid -s UUID -o value "$dev" 2>/dev/null | normalize)
                # Grab SERIAL and WWN safely (handles blanks and spacing)
                local kv serial_raw wwn_raw
                kv="$(lsblk -pdPno SERIAL,WWN "$dev" 2>/dev/null)" || kv=""
                serial_raw="$(sed -n 's/.*SERIAL="\([^"]*\)".*/\1/p' <<<"$kv")"
                wwn_raw="$(sed -n 's/.*WWN="\([^"]*\)".*/\1/p' <<<"$kv")"

                serial="$(normalize "$serial_raw")"
                wwn="$(normalize "$wwn_raw")"

                [[ -n $isdebug ]] && {
                    debugEcho "Comparing spec=$spec (resolved: $spec_resolved) with dev=$dev."
                    debugEcho "size=$size serial=$serial wwn=$wwn uuid=$uuid"
                }
                if [[ "x$spec_resolved" == "x$dev" || \
                      "x$spec_normalized" == "x$size" || \
                      "x$spec_normalized" == "x$wwn" || \
                      "x$spec_normalized" == "x$serial" || \
                      "x$spec_normalized" == "x$uuid" ]]; then
                    [[ -n $isdebug ]] && debugEcho "Matched spec $spec to device $dev (size=$size, serial=$serial, wwn=$wwn, uuid=$uuid)."
                    matched=1
                    disks="$disks $dev"
                    # remove matched dev from the pool
                    devs="$(echo " $devs " | sed "s# $dev # #g; s/^ *//; s/ *$//")"
                    break
                fi
            done

            if [[ $matched -eq 0 ]]; then
                rootpxe_console_message ERROR "Drive spec $spec does not match any available device." >&2
                return 75
            fi
        done

        disks=$(echo "$disks" | xargs)
        [[ -n $disks ]] || return 75

    elif [[ "x$imgType" == "xmpa" && "x$type" == "xdown" ]]; then
        # mpa target selection is a positional image-to-device binding, never
        # a best-effort inventory enumeration.  Every captured disk requires
        # a continuous size fact and its own partition-table inputs before a
        # permit can be requested.
        local -a expected_sizes=() actual_disks=() mapped=()
        local facts number exp expected_number=1 d match candidates used=" " spec spec_resolved requested=0 selected_index candidate_index candidate_size candidate_uuid candidate_kv candidate_serial candidate_wwn selector_matches
        facts=$(rootpxe_fixed_restore_disk_facts "$imagePath") || { handleError 'MPA deployment has missing, invalid, or ambiguous disk inventory metadata.'; return 1; }
        while IFS='|' read -r number exp; do
            [[ $number == "$expected_number" && $exp =~ ^[1-9][0-9]*$ && -s ${imagePath}/d${number}.mbr ]] || { handleError "MPA deployment is missing complete partition-table metadata for disk ${expected_number}."; return 1; }
            expected_sizes+=("$exp")
            expected_number=$((expected_number + 1))
        done <<<"$facts"
        (( ${#expected_sizes[@]} > 0 )) || { handleError 'MPA deployment has no target disk facts.'; return 1; }
        for d in $devs; do actual_disks+=("$d"); done
        for exp in "${expected_sizes[@]}"; do
            match=""; candidates=0
            for d in "${actual_disks[@]}"; do
                [[ $used == *" $d "* ]] && continue
                if [[ $(blockdev --getsize64 "$d" 2>/dev/null) == "$exp" ]]; then
                    match="$d"; candidates=$((candidates + 1))
                fi
            done
            [[ $candidates -eq 1 ]] || { handleError "Could not uniquely match disk for expected size $exp (mpa deployment requires one exact target per captured disk)."; return 1; }
            mapped+=("$match"); used+=" $match "
        done
        disks="${mapped[*]}"
        hd="${mapped[0]}"
        # fdrive may narrow the leading positions of the already-proven mpa
        # mapping.  It cannot append a device, reorder an image position, or
        # turn an unproven size/identity into a target selection.
        if [[ -n ${fdrive:-} ]]; then
            for spec in ${fdrive//,/ }; do
                spec_resolved=$(resolve_path "$spec")
                selector_matches=0; selected_index=-1
                for candidate_index in "${!mapped[@]}"; do
                    d=${mapped[$candidate_index]}
                    candidate_size=$(normalize "$(blockdev --getsize64 "$d" 2>/dev/null)")
                    candidate_uuid=$(normalize "$(blkid -s UUID -o value "$d" 2>/dev/null)")
                    candidate_kv=$(lsblk -pdPno SERIAL,WWN "$d" 2>/dev/null || :)
                    candidate_serial=$(normalize "$(sed -n 's/.*SERIAL="\([^"]*\)".*/\1/p' <<<"$candidate_kv")")
                    candidate_wwn=$(normalize "$(sed -n 's/.*WWN="\([^"]*\)".*/\1/p' <<<"$candidate_kv")")
                    if [[ $spec_resolved == "$d" || $(normalize "$spec") == "$candidate_size" || $(normalize "$spec") == "$candidate_uuid" || $(normalize "$spec") == "$candidate_serial" || $(normalize "$spec") == "$candidate_wwn" ]]; then
                        selector_matches=$((selector_matches + 1)); selected_index=$candidate_index
                    fi
                done
                [[ $selector_matches -eq 1 && $selected_index -eq $requested ]] || { handleError "MPA Host Primary Disk selector does not match the mapped disk order: $spec."; return 1; }
                requested=$((requested + 1))
            done
            [[ $requested -le ${#mapped[@]} ]] || { handleError 'MPA Host Primary Disk selector has too many mapped targets.'; return 1; }
        fi
        return 0
    elif [[ "x$imgType" == "xmpa" && "x$type" == "xup" ]]; then
        # Capture the complete fixed-image candidate list unless the task
        # explicitly constrained it through fdrive.
        disks=$(echo "$devs" | xargs)
        [[ -z $disks ]] && handleError "Could not determine a suitable disk automatically."
    else
        if [[ -n $largesize ]]; then
            # Auto-select largest available drive
            hd=$(
                for d in $devs; do
                    echo "$(blockdev --getsize64 "$d") $d"
                done | sort -k1,1nr -k2,2 | head -1 | cut -d' ' -f2
            )
        else
            for d in $devs; do
                hd="$d"
                break
            done
        fi
        [[ -z $hd ]] && handleError "Could not determine a suitable disk automatically."
        disks="$hd"
    fi

    # Set primary hard disk
    hd=$(awk '{print $1}' <<< "$disks")
}

# Finds the hard drive info and set's up the type
findHDDInfo() {
    dots "Looking for disk device(s)"
    getHardDisk || return $?
    if [[ -z $hd || -z $disks ]]; then
        echo "Failed"
        debugPause
        handleError "Could not find hard disk ($0)\n   Args Passed: $*"
    fi
    echo "Done"
    debugPause
    case $imgType in
        [Nn]|mps|dd)
            case $type in
                down)
                    diskSize=$(lsblk --bytes -dplno SIZE "$hd") || { handleError "Could not read disk size (${FUNCNAME[0]})"; return 1; }
                    [[ $diskSize =~ ^[1-9][0-9]*$ && ${#diskSize} -le 19 ]] || { handleError "Invalid disk size (${FUNCNAME[0]})"; return 1; }
                    [[ $diskSize -gt 2199023255552 ]] && layPartSize="2tB"
                    [[ $imgType == +([nN]) ]] && validResizeOS
                    ;;
                up)
                    dots "Reading Partition Tables"
                    if [[ $imgType == "dd" ]]; then
                        echo "Skipped"
                    else
                        runPartprobe "$hd"
                        getPartitions "$hd"
                        if [[ -z $parts ]]; then
                            echo "Failed"
                            debugPause
                            handleError "Could not find partitions ($0)\n    Args Passed: $*"
                        fi
                        echo "Done"
                    fi
                    debugPause
                    ;;
            esac
            rootpxe_console_message INFO "Using disk device: $hd."
            ;;
        mpa)
            case $type in
                up)
                    for disk in $disks; do
                        dots "Reading partition tables on disk device $disk"
                        getPartitions "$disk"
                        if [[ -z $parts ]]; then
                            echo "Failed"
                            debugPause
                            rootpxe_console_message WARN "No partitions found for disk device: $disk."
                            debugPause
                            continue
                        fi
                        echo "Done"
                        debugPause
                    done
                    ;;
            esac
            rootpxe_console_message INFO "Using disk devices: $disks."
            ;;
    esac
}

# Imaging complete
completeTasking() {
    # No progress request may outlive the data-phase end or overwrite a later
    # finalization/initialization phase. Reap first, then drain all milestones.
    killStatusReporter
    rootpxe_partition_progress_flush
    case $type in
        up)
            rootpxe_progress_data_phase_active && rootpxe_stage upload_complete "capture write finished, notifying server"
            chmod -R 775 "$imagePath" >/dev/null 2>&1 || handleError "PXEOS_STAGE=capture_finalize CODE=CAPTURE_ARTIFACT_PERMISSION_FAILED REASON=unable_to_finalize_storage_artifacts"
            . /bin/pxeos.imgcomplete
            ;;
        down)
            rootpxe_progress_data_phase_active && rootpxe_stage restore "deploy write finished, running completion"
            if rootpxe_deployment_identity_policy_enabled; then
                rootpxe_deployment_identity_request_plan "$hd" || handleError "PXEOS_STAGE=deployment_identity_plan CODE=IDENTITY_PLAN_REJECTED"
            fi
            if rootpxe_deployment_identity_private_enabled; then
                rootpxe_deployment_identity_request_private || handleError "PXEOS_STAGE=system_initialization CODE=INITIALIZATION_PRIVATE_CONFIG_UNAVAILABLE"
            fi
            if ! rootpxe_cloud_init_policy_enabled && { [[ ${changeHostname:-false} == true ]] || ( rootpxe_deployment_identity_windows_policy_enabled && jq -e '.systemIdentity.sysprep == true' "$deploymentIdentityPolicyFile" >/dev/null 2>&1 ); }; then
                unset rootpxe_initialization_failure_reason
                rootpxe_apply_hostname_for_disk "$hd" || handleError "PXEOS_STAGE=system_initialization CODE=SYSTEM_INITIALIZATION_FAILED REASON=${rootpxe_initialization_failure_reason:-unknown}"
            fi
            rootpxe_apply_cloud_init || handleError "PXEOS_STAGE=cloud_init CODE=CLOUD_INIT_INJECTION_FAILED REASON=${rootpxe_cloud_init_error:-unknown}"
            if rootpxe_deployment_identity_policy_enabled; then
				rootpxe_deployment_identity_report_result "${rootpxe_deployment_identity_hostname_result:-false}" "${rootpxe_deployment_identity_sysprep_result:-false}" "${rootpxe_deployment_identity_cloud_init_result:-false}" || handleError "PXEOS_STAGE=deployment_identity_result CODE=IDENTITY_RESULT_REJECTED"
            fi
            rootpxe_deployment_identity_cleanup_private
            rootpxe_prepare_uefi_boot ${disks:-${hd:-}}
            . /bin/pxeos.imgcomplete
            ;;
    esac
}
# Corrects mbr layout for Vista OS
#
# $1 is the disk to correct for
correctVistaMBR() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    dots "Correcting Vista MBR"
    dd if=$disk of=/tmp.mbr count=1 bs=512 >/dev/null 2>&1
    case $? in
        0)
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Could not create backup (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    xxd /tmp.mbr /tmp.mbr.txt >/dev/null 2>&1
    case $? in
        0)
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "xxd command failed (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    rm /tmp.mbr >/dev/null 2>&1
    case $? in
        0)
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Couldn't remove /tmp.mbr file (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    pxeosmbrfix /tmp.mbr.txt /tmp.mbr.fix.txt >/dev/null 2>&1
    case $? in
        0)
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "pxeosmbrfix failed to operate (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    rm /tmp.mbr.txt >/dev/null 2>&1
    case $? in
        0)
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Could not remove the text file (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    xxd -r /tmp.mbr.fix.txt /mbr.mbr >/dev/null 2>&1
    case $? in
        0)
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Could not run second xxd command (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    rm /tmp.mbr.fix.txt >/dev/null 2>&1
    case $? in
        0)
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Could not remove the fix file (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    rootpxe_require_unused_target_disks "$disk" || return 1
    dd if=/mbr.mbr of="$disk" count=1 bs=512 >/dev/null 2>&1
    case $? in
        0)
            echo "Done"
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Could not apply fixed MBR (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    debugPause
}
# Prints an error with visible information
#
# $1 is the string to inform what went wrong
handleError() {
    local str="$1" safe_str error_response='' cleanup_status=0
    local parts=""
    local part=""
    safe_str=$(rootpxe_redact_diagnostic "$str")
    rootpxe_diagnostic_cleanup
    if [[ ${rootpxe_capture_direct:-no} == yes ]]; then rootpxe_capture_direct_quiesce; fi
    # A fetched initialization payload may contain an XML credential, Cloud-init
    # secret, or password hash. Remove them before retry wait, diagnostics, or reboot.
    declare -F rootpxe_deployment_identity_cleanup_private >/dev/null 2>&1 && rootpxe_deployment_identity_cleanup_private
    declare -F rootpxe_cloud_init_cleanup_private >/dev/null 2>&1 && rootpxe_cloud_init_cleanup_private
    rootpxe_task_console_failure ERROR "$safe_str"
    rootpxe_failure_begin || exit 1
    #
    # expand the file systems in the restored partitions
    #
    # Windows 7, 8, 8.1:
    # Windows 2000/XP, Vista:
    # Linux:
    if [[ -n ${2:-} ]]; then
        case $osid in
            [1-2]|4|[5-7]|9|10|11|50|51)
                if [[ -n "$hd" ]]; then
                    getPartitions "$hd"
                    for part in $parts; do
                        expandPartition "$part"
                    done
                fi
                ;;
        esac
    fi
    if rootpxe_require_task_context; then
        if [[ -n ${rootpxe_storage_workspace:-} && ${rootpxe_storage_released:-no} != yes ]]; then
            rootpxe_storage_failure_cleanup "$safe_str" || cleanup_status=$?
            if (( cleanup_status == 2 )); then
                rootpxe_console_message WARN 'Failure wait timed out. Storage cleanup is unconfirmed; remote protection is retained.'
                exit 2
            fi
            if [[ ${rootpxe_storage_recovery_completed:-no} == yes ]]; then exit 0; fi
            error_response=${rootpxe_storage_failure_response:-${rootpxe_error_report_response:-}}
        fi
        rootpxe_error_wait_for_retry "$safe_str" "PXEOS_ERROR" console_shown "$error_response"
        return_code=$?
        exit "$return_code"
    fi
    if [[ -z $isdebug ]]; then
        if [[ -n ${rootpxe_deploy_control_dir:-} ]]; then
            printf '[WARN]  Deployment failed. PXEOS remains available.\n'
        else
            printf '[WARN]  System will reboot in 60s.\n'
            usleep 60000000
        fi
    else
        debugPause
    fi
    exit 1
}
# Prints a visible banner describing an issue but not breaking
#
# $1 The string to inform the user what the problem is
handleWarning() {
    local str="$1"
    rootpxe_task_console_failure WARN "$str"
    rootpxe_diagnostic_cleanup
    printf '\n[INFO]  Continuing in 60s.\n'
    usleep 60000000
    debugPause
}
# Re-reads the partition table of the disk passed
#
# $1 is the disk
runPartprobe() {
    local disk="$1"
    local attempt
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    umount /ntfs /bcdstore >/dev/null 2>&1
    for ((attempt=1; attempt<=5; attempt++)); do
        udevadm settle --timeout=5
        if blockdev --rereadpt "$disk" >/dev/null 2>&1; then return 0; fi
        (( attempt == 5 )) || sleep 1
    done
    handleError "Failed to read back partitions (${FUNCNAME[0]})\n   Args Passed: $*"
    return 1
}
# Sends a command list to a file for use when debugging
#
# $1 The string of the command needed to run.
debugCommand() {
    local str="$1"
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            # Keep the API, never retain the original command arguments.
            local command=${str%%[[:space:]]*}
            [[ $command =~ ^[A-Za-z0-9_./+-]+$ && ${#command} -le 128 ]] || command=unknown
            rootpxe_task_log_append "OP=debug_command COMMAND=$command ARGS=omitted" || rootpxe_task_log_notice
            ;;
    esac
}
# Escapes the passed item where needed
#
# $1 the item that needs to be escaped
escapeItem() {
    local item="$1"
    echo $item | sed -r 's%/%\\/%g'
}
# uploadFormat
# Description:
# Starts the single-file capture writer for the selected codec and level.
# Expects first argument to be the fifo to send to.
# Expects part of the filename in the case of resizable
#    uses .000 as an unfinished single-file artifact
#
# $1 The fifo name (file in file out)
# $2 The file to upload into on the server
rootpxe_prepare_capture_output_path() {
    local base="$1" output="$2" relative parent current segment
    local -a _rootpxe_output_parts=()
    [[ -d $base && ! -L $base && $output == "$base/"* ]] || return 1
    relative=${output#"$base/"}
    rootpxe_safe_relative_path "$relative" >/dev/null || return 1
    parent=$(dirname "$relative") || return 1
    current="$base"
    [[ $parent == . ]] || {
        IFS=/ read -r -a _rootpxe_output_parts <<< "$parent"
        for segment in "${_rootpxe_output_parts[@]}"; do
            [[ -d $current && ! -L $current ]] || return 1
            current="$current/$segment"
            if [[ -e $current ]]; then
                [[ -d $current && ! -L $current ]] || return 1
            else
                mkdir "$current" || return 1
                [[ -d $current && ! -L $current ]] || return 1
            fi
        done
    }
}

uploadFormat() {
    local fifo="$1"
    local file="$2"
    [[ -z $fifo ]] && handleError "Missing file in file out (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $file ]] && handleError "Missing file name to store (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ ${imgFormat:-} == 0 || ${imgFormat:-} == 5 ]] || { handleError "PXEOS_STAGE=capture CODE=IMAGE_FORMAT_INVALID REASON=unsupported_or_missing_format"; return 1; }
    local level=${PIGZ_COMP:--6}
    [[ $level == 0 || $level =~ ^-[1-9]$ ]] || { handleError "PXEOS_STAGE=capture CODE=COMPRESSION_LEVEL_INVALID REASON=unsupported_level_for_format"; return 1; }
    # Only whole-disk dd uses a server-provided nested image name.  Partition
    # captures retain their existing prepared-directory contract.
    if [[ ${imgType:-} == dd && -n ${imagePath:-} ]]; then
        rootpxe_prepare_capture_output_path "$imagePath" "$file" || { handleError "PXEOS_STAGE=capture CODE=CAPTURE_ARTIFACT_PATH_INVALID REASON=unsafe_or_unavailable_output_parent"; return 1; }
    fi
    if [[ ! -e $fifo ]]; then
        mkfifo "$fifo" >/dev/null 2>&1 || handleError "PXEOS_STAGE=capture CODE=CAPTURE_PIPELINE_SETUP_FAILED REASON=unable_to_create_capture_fifo"
    fi
    [[ ${writer_pids+x} ]] || writer_pids=()
    local -a compressor=()
    if [[ $level == 0 ]]; then compressor=(cat)
    elif [[ $imgFormat == 0 ]]; then compressor=(pigz "$level")
    else compressor=(zstdmt --rsyncable "$level")
    fi
    if [[ ${rootpxe_capture_direct:-no} == yes ]]; then
        setsid "${compressor[@]}" <"$fifo" >"${file}.000" &
    else
        ( set -o pipefail; "${compressor[@]}" <"$fifo" | rootpxe_storage_write_payload "$file" ) &
    fi
    rootpxe_last_writer_pid=$!
    writer_pids+=("$rootpxe_last_writer_pid")
}

# 等待指定 capture writer 并从待等待集合移除。调用方必须在宣告分区
# 捕获成功或移动分片前调用它，避免后端存储失败被延迟或掩盖。
rootpxe_wait_for_writer() {
    local pid="$1"
    local writer_pid status=0
    local remaining=()
    [[ $pid =~ ^[0-9]+$ ]] || return 1
    while :; do
        status=0; wait "$pid" || status=$?
        kill -0 "$pid" 2>/dev/null || break
    done
    for writer_pid in "${writer_pids[@]:-}"; do
        [[ $writer_pid == "$pid" ]] || remaining+=("$writer_pid")
    done
    writer_pids=("${remaining[@]}")
    return "$status"
}
rootpxe_wait_for_writers() {
    [[ ${#writer_pids[@]} -gt 0 ]] || return 0
    local pid writer_status=0
    for pid in "${writer_pids[@]}"; do
        if rootpxe_wait_for_writer "$pid"; then
            :
        else
            writer_status=$?
        fi
    done
    writer_pids=()
    [[ $writer_status -eq 0 ]] || handleError "PXEOS_STAGE=capture_write CODE=CAPTURE_WRITER_FAILED REASON=storage_writer_or_compressor_failed"
}
# Thank you, fractal13 Code Base
#
# Save enough MBR and embedding area to capture all of GRUB
# Strategy is to capture EVERYTHING before the first partition.
# Then, leave a marker that this is a GRUB MBR for restoration.
# We could get away with less storage, but more details are required
# to parse the information correctly.  It would make the process
# more complicated.
#
# See the discussion about the diskboot.img and the sector list
# here: http://banane-krumm.de/bootloader/grub2.html
#
# Expects:
# the device name (e.g. /dev/sda) as the first parameter,
# the disk number (e.g. 1) as the second parameter
# the directory to store images in (e.g. /image/dev/xyz) as the third parameter
#
# $1 is the disk
# $2 is the disk number
# $3 is the image path to save the file to.
# $4 is the determinator of sgdisk use or not
saveGRUB() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local sgdisk="${4:-}"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    # Determine the number of sectors to copy
    # Hack Note: print $4+0 causes the column to be interpretted as a number
    #            so the comma is tossed
    local partition_table count has_grub sector_size
    partition_table=$(flock "$disk" sfdisk -d "$disk" 2>/dev/null) || return 1
    count=$(awk '{if (match($0, /start=[[:space:]]*[1-9][0-9]*/)) { val = substr($0, RSTART, RLENGTH); sub(/^start=[[:space:]]*/, "", val); print val }}' <<<"$partition_table" | sort -n | head -n1)
    [[ $count =~ ^[1-9][0-9]*$ ]] || return 1
    sector_size=$(blockdev --getss "$disk" 2>/dev/null || true)
    [[ $sector_size =~ ^[1-9][0-9]*$ ]] || sector_size=512
    has_grub=$(
        set +e
        dd if="$disk" bs=512 count=1 2>/dev/null | grep -i 'grub'
        status=("${PIPESTATUS[@]}")
        [[ ${status[0]} -eq 0 && ${status[1]} -le 1 ]]
    ) || return 1
    local hasgrubfilename=""
    if [[ -n $has_grub ]]; then
        hasGrubFileName "$imagePath" "$disk_number" "$sgdisk"
        touch "$hasgrubfilename" || return 1
    fi
    # Ensure that no more than 2048 logical sectors are copied (matches preflight & restore).
    [[ $count -gt 2048 ]] && count=2048
    [[ $count -eq 8 || $count -eq 63 ]] && count=1
    local mbrfilename=""
    MBRFileName "$imagePath" "$disk_number" "mbrfilename" "$sgdisk"
    dd if="$disk" of="$mbrfilename" count="$count" bs="$sector_size" >/dev/null 2>&1
}
# Checks for the existence of the grub embedding area in the image directory.
# Echos 1 for true, and 0 for false.
#
# Expects:
# the device name (e.g. /dev/sda) as the first parameter,
# the disk number (e.g. 1) as the second parameter
# the directory images stored in (e.g. /image/xyz) as the third parameter
# $1 is the disk
# $2 is the disk number
# $3 is the image path
# $4 is the sgdisk determinator
hasGRUB() {
    local disk_number="$1"
    local imagePath="$2"
    local sgdisk="$3"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local hasgrubfilename=""
    hasGrubFileName "$imagePath" "$disk_number" "$sgdisk"
    hasGRUB=0
    [[ -e $hasgrubfilename ]] && hasGRUB=1
}
# Restore the grub boot record and all of the embedding area data
# necessary for grub2.
#
# Expects:
# the device name (e.g. /dev/sda) as the first parameter,
# the disk number (e.g. 1) as the second parameter
# the directory images stored in (e.g. /image/xyz) as the third parameter
# $1 is the disk
# $2 is the disk number
# $3 is the image path
# $4 is the sgdisk determinator
restoreGRUB() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local sgdisk="$4"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local tmpMBR=""
    if [[ -n $sgdisk ]]; then
        local hasGRUB=0
        hasGRUB "$disk_number" "$imagePath" "$sgdisk"
        # GPT 的 dN.mbr 是结构化 sgdisk backup，绝不能当作 raw boot。
        (( hasGRUB == 1 )) || return 0
        tmpMBR="$imagePath/d${disk_number}.grub.mbr"
    else
        MBRFileName "$imagePath" "$disk_number" "tmpMBR" "$sgdisk"
    fi
    local count
    count=$(rootpxe_preflight_raw_boot_sector_count "$tmpMBR") || return 1
    rootpxe_require_unused_target_disks "$disk" || return 1
    dd "if=$tmpMBR" "of=$disk" bs=512 "count=$count" >/dev/null 2>&1 || return 1
    runPartprobe "$disk"
}
# Waits for enter if system is debug type
debugPause() {
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            rootpxe_console_prompt INFO "${*:-Press Enter to continue.}"
            read -r
            ;;
        *)
            return
            ;;
    esac
}
debugEcho() {
    local str="$*"
    case $isdebug in
        [Yy][Ee][Ss]|[Yy])
            rootpxe_console_message INFO "$str"
            ;;
        *)
            return
            ;;
    esac
}
majorDebugEcho() {
    [[ $ismajordebug -ge 1 ]] && rootpxe_console_message INFO "$*"
}
majorDebugPause() {
    [[ ! $ismajordebug -gt 0 ]] && return
    rootpxe_console_prompt INFO "${*:-Press Enter to continue.}"
    read -r
}
swapUUIDFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    swapuuidfilename="$imagePath/d${disk_number}.original.swapuuids"
}
sfdiskPartitionFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sfdiskoriginalpartitionfilename="$imagePath/d${disk_number}.partitions"
}
sfdiskLegacyOriginalPartitionFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sfdisklegacyoriginalpartitionfilename="$imagePath/d${disk_number}.original.partitions"
}
sfdiskMinimumPartitionFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sfdiskminimumpartitionfilename="$imagePath/d${disk_number}.minimum.partitions"
}
sfdiskOriginalPartitionFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sfdiskPartitionFileName "$imagePath" "$disk_number"
}
sgdiskOriginalPartitionFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    sgdiskoriginalpartitionfilename="$imagePath/d${disk_number}.sgdisk.original.partitions"
}
fixedSizePartitionsFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    fixed_size_file="$imagePath/d${disk_number}.fixed_size_partitions"
}
hasGrubFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local sgdisk="$3"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    hasgrubfilename="$imagePath/d${disk_number}.has_grub"
    [[ -n $sgdisk ]] && hasgrubfilename="$imagePath/d${disk_number}.grub.mbr"
}
MBRFileName() {
    local imagePath="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local varVar="$3"
    local sgdisk="$4"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $varVar ]] && handleError "No variable to set passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local mbr=""
    local hasGRUB=0
    hasGRUB "$disk_number" "$imagePath" "$sgdisk"
    [[ -n $sgdisk && $hasGRUB -eq 1 ]] && mbr="$imagePath/d${disk_number}.grub.mbr" || mbr="$imagePath/d${disk_number}.mbr"
    case $type in
        down)
            [[ ! -f $mbr && -n $mbrfile ]] && mbr="$mbrfile"
            printf -v "$varVar" '%s' "$mbr"
            [[ -z $mbr ]] && handleError "Image store corrupt, unable to locate MBR, no default file specified (${FUNCNAME[0]})\n    Args Passed: $*\n    $varVar Variable set to: ${!varVar}"
            [[ ! -f $mbr ]] && handleError "Image store corrupt, unable to locate MBR, no file found (${FUNCNAME[0]})\n    Args Passed: $*\n    Variable set to: ${!varVar}\n    $varVar Variable set to: ${!varVar}"
            ;;
        up)
            printf -v "$varVar" '%s' "$mbr"
            ;;
    esac
}
EBRFileName() {
    local path="$1"  # e.g. /net/dev/foo
    local disk_number="$2"    # e.g. 1
    local part_number="$3"    # e.g. 5
    [[ -z $path ]] && handleError "No path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $part_number ]] && ebrfilename="" || ebrfilename="$path/d${disk_number}p${part_number}.ebr"
}
tmpEBRFileName() {
    local disk_number="$1"
    local part_number="$2"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $part_number ]] && handleError "No partition number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local ebrfilename=""
    EBRFileName "/tmp" "$disk_number" "$part_number"
    tmpebrfilename="$ebrfilename"
}
#
# Works for MBR/DOS or GPT style partition tables
# Only saves PT information if the type is "all" or "mbr"
#
# For MBR/DOS style PT
#   Saves the MBR as everything before the start of the first partition (512+ bytes)
#      This includes the DOS MBR or GRUB.  Don't know about other bootloaders
#      This includes the 4 primary partitions
#   The EBR of extended and logical partitions is actually the first 512 bytes of
#      the partition, so we don't need to save/restore them here.
#
#
savePartitionTablesAndBootLoaders() {
    local disk="$1"                    # e.g. /dev/sda
    local disk_number="$2"                 # e.g. 1
    local imagePath="$3"               # e.g. /net/dev/foo
    local osid="$4"                    # e.g. 50
    local imgPartitionType="$5"
    local sfdiskfilename="$6"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $osid ]] && handleError "No osid passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No img part type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if [[ -z $sfdiskfilename ]]; then
        sfdiskPartitionFileName "$imagePath" "$disk_number"
        sfdiskfilename="$sfdiskoriginalpartitionfilename"
    fi
    local hasgpt=0
    hasGPT "$disk"
    local have_extended_partition=0  # e.g. 0 or 1-n (extended partition count)
    local strdots=""
    [[ $hasgpt -eq 0 ]] && have_extended_partition=$(flock "$disk" sfdisk -l "$disk" 2>/dev/null | grep -E "^${disk}.* (Extended|W95 Ext'd \(LBA\)|Linux extended)$" | wc -l)
    runPartprobe "$disk"
    case $hasgpt in
        0)
            strdots="Saving Partition Tables (MBR)"
            case $osid in
                4|50|51)
                    [[ $disk_number -eq 1 ]] && strdots="Saving Partition Tables and GRUB (MBR)"
                    ;;
            esac
            dots "$strdots"
            saveGRUB "$disk" "$disk_number" "$imagePath" || handleError "Could not save MBR boot metadata (${FUNCNAME[0]})"
            flock "$disk" sfdisk -d "$disk" 2>/dev/null > "$sfdiskfilename" || handleError "Could not save MBR partition table (${FUNCNAME[0]})"
            echo "Done"
            debugPause
            [[ $have_extended_partition -ge 1 ]] && saveAllEBRs "$disk" "$disk_number" "$imagePath"
            ;;
        1)
            dots "Saving Partition Tables (GPT)"
            saveGRUB "$disk" "$disk_number" "$imagePath" "true" || handleError "Could not save GPT boot metadata (${FUNCNAME[0]})"
            sgdisk -b "$imagePath/d${disk_number}.mbr" $disk >/dev/null 2>&1
            if [[ ! $? -eq 0 ]]; then
                echo "Failed"
                debugPause
                handleError "Error trying to save GPT partition tables (${FUNCNAME[0]})\n   Args Passed: $*"
            fi
            flock "$disk" sfdisk -d "$disk" 2>/dev/null > "$sfdiskfilename" || handleError "Could not save GPT partition table (${FUNCNAME[0]})"
            echo "Done"
            ;;
    esac
    runPartprobe "$disk"
    debugPause
}
clearPartitionTables() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ $nombr -eq 1 ]] && return
    rootpxe_require_unused_target_disks "$disk" || return 1
    if declare -F rootpxe_wipe_target_disk_signatures >/dev/null 2>&1; then
        rootpxe_wipe_target_disk_signatures "$disk"
    fi
    dots "Erasing current MBR/GPT Tables"
    sgdisk -Z $disk >/dev/null 2>&1
    case $? in
        0)
            echo "Done"
            ;;
        2)
            echo "Done"
            rootpxe_console_message WARN 'Cleared a corrupted partition table.'
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Error trying to erase partition tables (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    runPartprobe "$disk"
    debugPause
}
# Restores the partition tables and boot loaders
#
# $1 is the disk
# $2 is the disk number
# $3 is the image path
# $4 is the osid
# $5 is the image partition type
restorePartitionTablesAndBootLoaders() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local osid="$4"
    local imgPartitionType="$5"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $osid ]] && handleError "No osid passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No image part type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local tmpMBR=""
    local strdots=""
    if [[ $nombr -eq 1 ]]; then
        rootpxe_console_message INFO 'Skipping partition tables and MBR.'
        debugPause
        return
    fi
    # Sector validation has to happen before the first destructive operation.
    # The sfdisk capture metadata is present for both MBR and GPT resizable
    # images; absent legacy metadata keeps its established compatibility path.
    local sector_partition_file=""
    sfdiskPartitionFileName "$imagePath" "$disk_number"
    sector_partition_file="$sfdiskoriginalpartitionfilename"
    # Resolve and validate the actual selected boot/table artifact before a
    # sector-size reformat or table clear.  The top-level preflight protects
    # ordinary downloads, but this function is also called by compatibility
    # paths and must never clear a target first and discover a missing MBR.
    MBRFileName "$imagePath" "$disk_number" "tmpMBR"
    [[ -r $tmpMBR && -s $tmpMBR ]] || handleError "Image Store Corrupt: Unable to locate readable MBR (${FUNCNAME[0]})\n   Args Passed: $*"
    local table_type="" boot_count
    getDesiredPartitionTableType "$imagePath" "$disk_number"
    if [[ $table_type == GPT ]]; then
        if [[ -e $imagePath/d${disk_number}.grub.mbr || -L $imagePath/d${disk_number}.grub.mbr ]]; then
            boot_count=$(rootpxe_preflight_raw_boot_sector_count "$imagePath/d${disk_number}.grub.mbr") || { handleError "Invalid raw GPT boot artifact (${FUNCNAME[0]})"; return 1; }
        fi
    else
        boot_count=$(rootpxe_preflight_raw_boot_sector_count "$tmpMBR") || { handleError "Invalid raw MBR boot artifact (${FUNCNAME[0]})"; return 1; }
    fi
    unset rootpxe_nvme_reformatted_disk
    validateImageSectorSize "$disk" "$sector_partition_file"
    if [[ -n ${rootpxe_nvme_reformatted_disk:-} && $rootpxe_nvme_reformatted_disk != "$disk" ]]; then
        if [[ -n ${rootpxe_disk_permit_disk_map_file:-} ]]; then
            rootpxe_update_disk_permit_binding_path "$disk" "$rootpxe_nvme_reformatted_disk" || { handleError "PXEOS_STAGE=sector_validation CODE=DISK_PERMIT_DENIED REASON=nvme_reformat_binding_update_failed"; return 1; }
        fi
        local old_disk="$disk" updated_disks="" item
        disk="$rootpxe_nvme_reformatted_disk"
        [[ ${hd:-} != "$old_disk" ]] || hd="$disk"
        for item in ${disks:-}; do
            [[ $item == "$old_disk" ]] && item="$disk"
            updated_disks+="${updated_disks:+ }$item"
        done
        [[ -z $updated_disks ]] || disks="$updated_disks"
    fi
    clearPartitionTables "$disk"
    majorDebugEcho "Partition table should be empty now."
    majorDebugShowCurrentPartitionTable "$disk" "$disk_number"
    majorDebugPause
    majorDebugEcho "Trying to restore to $table_type partition table."
    if [[ $table_type == GPT ]]; then
        dots "Restoring Partition Tables (GPT)"
        rootpxe_diagnostic_begin sgdisk-restore.log || { handleError "Could not collect raw GPT restore diagnostic"; return 1; }
        local sgdisk_raw=$rootpxe_log_raw_path
        restoreGRUB "$disk" "$disk_number" "$imagePath" "true" || { handleError "Failed to restore raw GPT boot artifact (${FUNCNAME[0]})"; return 1; }
        rootpxe_require_unused_target_disks "$disk" || return 1
        sgdisk -z $disk >/dev/null 2>&1
        rootpxe_require_unused_target_disks "$disk" || return 1
        rootpxe_diagnostic_call sgdisk-restore.log "$sgdisk_raw" overwrite sgdisk -gl $tmpMBR $disk
        sgdiskexit="$?"
        if [[ ! $sgdiskexit -eq 0 ]]; then
            echo "Failed"
            debugPause
            handleError "Error trying to restore GPT partition tables (${FUNCNAME[0]})\n    Exit returned code: $sgdiskexit\n    Info: $(cat "$sgdisk_raw")"
        fi
        rootpxe_diagnostic_cleanup
        global_gptcheck="yes"
        echo "Done"
    else
        case $osid in
            50|51)
                strdots="Restoring Partition Tables and GRUB (MBR)"
                ;;
            *)
                strdots="Restoring Partition Tables (MBR)"
                ;;
        esac
        dots "$strdots"
        restoreGRUB "$disk" "$disk_number" "$imagePath" || { handleError "Failed to restore raw MBR boot artifact (${FUNCNAME[0]})"; return 1; }
        echo "Done"
        debugPause
        majorDebugShowCurrentPartitionTable "$disk" "$disk_number"
        majorDebugPause
        ebrcount=$(ls -1 $imagePath/*.ebr 2>/dev/null | wc -l)
        [[ $ebrcount -gt 0 ]] && restoreAllEBRs "$disk" "$disk_number" "$imagePath" "$imgPartitionType"
        local sfdiskoriginalpartitionfilename=""
        local sfdisklegacyoriginalpartitionfilename=""
        sfdiskPartitionFileName "$imagePath" "$disk_number"
        sfdiskLegacyOriginalPartitionFileName "$imagePath" "$disk_number"
        if [[ -r $sfdiskoriginalpartitionfilename ]]; then
            dots "Inserting Extended partitions (Original)"
            applySfdiskPartitions "$disk" "$sfdiskoriginalpartitionfilename"
            echo "Done"
        elif [[ -e $sfdisklegacyoriginalpartitionfilename ]]; then
            dots "Inserting Extended partitions (Legacy)"
            applySfdiskPartitions "$disk" "$sfdisklegacyoriginalpartitionfilename"
            echo "Done"
        else
            rootpxe_console_message INFO 'No extended partitions found.'
        fi
    fi
    debugPause
    runPartprobe "$disk"
    majorDebugShowCurrentPartitionTable "$disk" "$disk_number"
    majorDebugPause
}
savePartition() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No drive number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local part_number=0
    local exitcode=0
    local writer_exitcode=0
    local progress_decoder=0
    getPartitionNumber "$part"
    local fstype=""
    fsTypeSetting "$part"
    [[ $fstype == lvm ]] || rootpxe_partition_progress_item "d${disk_number}:p${part_number}" preparing 0 "准备抓取"
    local parttype=""
    local imgpart=""
    local fifoname="/tmp/pigz1"
    if [[ $imgPartitionType != all && $imgPartitionType != $part_number ]]; then
        rootpxe_console_message INFO "Skipping partition $part ($part_number)."
        rootpxe_partition_progress_item "d${disk_number}:p${part_number}" skipped - "未选择抓取"
        debugPause
        return
    fi
    rootpxe_console_message INFO "Processing partition: $part ($part_number)."
    debugPause
    getPartType "$part"
    local ebrfilename=""
    local swapuuidfilename=""
    # An extended partition is an EBR container, never an image payload.
    case $parttype in
        5|f|85|0x5|0xf|0x85)
            rootpxe_console_message INFO 'Not capturing extended partition content.'
            debugPause
            EBRFileName "$imagePath" "$disk_number" "$part_number"
            touch "$ebrfilename"
            rootpxe_partition_progress_item "d${disk_number}:p${part_number}" skipped - "扩展分区容器"
            rm -rf "$fifoname" >/dev/null 2>&1
            return
            ;;
    esac
    case $fstype in
        lvm)
            # A LVM PV is captured exclusively through its supported linear
            # LVs.  Never let the generic imager create a raw PV payload.
            rootpxe_lvm_is_pv_partition "$part" || handleError "Unsupported LVM PV topology. (${FUNCNAME[0]})"
            rootpxe_capture_lvm_volumes "$imagePath" || handleError "PXEOS_STAGE=capture CODE=${rootpxe_lvm_capture_error_code:-LVM_CAPTURE_FAILED} REASON=${rootpxe_lvm_capture_error_reason:-unknown}"
            # LVM reports the PV container and each LV itself with metadata-only
            # progress. Do not fall through to the generic payload 100%.
            return 0
            ;;
        swap)
            rootpxe_console_message INFO 'Saving swap partition UUID.'
            swapUUIDFileName "$imagePath" "$disk_number"
            if saveSwapUUID "$swapuuidfilename" "$part" && rootpxe_partition_progress_swap_uuid_saved "$swapuuidfilename" "$part_number"; then
                rootpxe_partition_progress_item "d${disk_number}:p${part_number}" completed - "交换分区元数据已保存"
            else
                # Metadata is best effort: report the absent UUID accurately
                # but never change the capture task's success/failure outcome.
                rootpxe_partition_progress_item "d${disk_number}:p${part_number}" failed - "未保存交换分区 UUID"
            fi
            rootpxe_partition_progress_clear_current_item
            rm -rf "$fifoname" >/dev/null 2>&1 || true
            return 0
            ;;
        imager)
            rootpxe_console_message INFO "Using partclone.$fstype."
            debugPause
            imgpart="$imagePath/d${disk_number}p${part_number}.img"
            if ! rootpxe_partclone_progress_prepare; then
                rm -f "$fifoname" >/dev/null 2>&1 || true
                handleError "PXEOS_STAGE=capture CODE=CAPTURE_PROGRESS_SETUP_FAILED REASON=unable_to_start_partclone_stderr_decoder"
            fi
            if ! uploadFormat "$fifoname" "$imgpart"; then
                rootpxe_partclone_progress_abort || true
                rm -f "$fifoname" >/dev/null 2>&1 || true
                handleError "PXEOS_STAGE=capture CODE=CAPTURE_PIPELINE_SETUP_FAILED REASON=unable_to_start_capture_writer"
            fi
            rootpxe_partition_progress_item "d${disk_number}:p${part_number}" running 0 "开始复制"
            rootpxe_partition_progress_current_item "d${disk_number}:p${part_number}"
            rootpxe_partclone_progress_start_collector
            if LC_ALL=C TERM="$rootpxe_partclone_progress_term" rootpxe_capture_run_producer partclone.$fstype "${rootpxe_partclone_progress_args[@]}" -n "Storage Location $storage, Image name $img" -cs "$part" -O "$fifoname" -f 1 2>"$rootpxe_partclone_progress_stderr_target"; then
                exitcode=0
            else
                exitcode=$?
            fi
            rootpxe_partclone_progress_wait || progress_decoder=$?
            if rootpxe_wait_for_writer "$rootpxe_last_writer_pid"; then
                writer_exitcode=0
            else
                writer_exitcode=$?
            fi
            if [[ $exitcode -ne 0 ]]; then
                rm -f "$fifoname" >/dev/null 2>&1 || true
                handleError "PXEOS_STAGE=capture CODE=CAPTURE_PARTCLONE_FAILED REASON=partition_${part_number}_${fstype}"
            fi
            if [[ $progress_decoder -ne 0 ]]; then
                rm -f "$fifoname" >/dev/null 2>&1 || true
                handleError "PXEOS_STAGE=capture CODE=CAPTURE_PROGRESS_FAILED REASON=partclone_stderr_decoder_failed"
            fi
            if [[ $writer_exitcode -ne 0 ]]; then
                rm -f "$fifoname" >/dev/null 2>&1 || true
                handleError "PXEOS_STAGE=capture CODE=CAPTURE_PIPELINE_FAILED REASON=storage_writer_or_compressor_failed"
            fi
            mv "${imgpart}.000" "$imgpart" >/dev/null 2>&1 || handleError "PXEOS_STAGE=capture CODE=CAPTURE_ARTIFACT_FINALIZE_FAILED REASON=unable_to_finalize_image_artifact"
            rootpxe_console_message INFO 'Image captured.'
            debugPause
            ;;
        *)
            case $parttype in
                5|f|85|0x5|0xf|0x85)
                    rootpxe_console_message INFO 'Not capturing extended partition content.'
                    debugPause
                    EBRFileName "$imagePath" "$disk_number" "$part_number"
                    touch "$ebrfilename"
                    ;;
                *)
                    rootpxe_console_message INFO "Using partclone.$fstype."
                    debugPause
                    imgpart="$imagePath/d${disk_number}p${part_number}.img"
                    if [[ $fstype == xfs ]] && ! rootpxe_xfs_capture_preflight "$part"; then
                        handleError "PXEOS_STAGE=capture CODE=XFS_CAPTURE_PREFLIGHT_FAILED REASON=partition_${part_number}_${rootpxe_xfs_capture_error:-unknown}"
                        return 1
                    fi
                    if ! rootpxe_partclone_progress_prepare; then
                        rm -f "$fifoname" >/dev/null 2>&1 || true
                        handleError "PXEOS_STAGE=capture CODE=CAPTURE_PROGRESS_SETUP_FAILED REASON=unable_to_start_partclone_stderr_decoder"
                    fi
                    if ! uploadFormat "$fifoname" "$imgpart"; then
                        rootpxe_partclone_progress_abort || true
                        rm -f "$fifoname" >/dev/null 2>&1 || true
                        handleError "PXEOS_STAGE=capture CODE=CAPTURE_PIPELINE_SETUP_FAILED REASON=unable_to_start_capture_writer"
                    fi
                    rootpxe_partition_progress_item "d${disk_number}:p${part_number}" running 0 "开始复制"
                    rootpxe_partition_progress_current_item "d${disk_number}:p${part_number}"
                    rootpxe_partclone_progress_start_collector
                    if LC_ALL=C TERM="$rootpxe_partclone_progress_term" rootpxe_capture_run_producer partclone.$fstype "${rootpxe_partclone_progress_args[@]}" -n "Storage Location $storage, Image name $img" -cs "$part" -O "$fifoname" -f 1 -a0 2>"$rootpxe_partclone_progress_stderr_target"; then
                        exitcode=0
                    else
                        exitcode=$?
                    fi
                    rootpxe_partclone_progress_wait || progress_decoder=$?
                    if rootpxe_wait_for_writer "$rootpxe_last_writer_pid"; then
                        writer_exitcode=0
                    else
                        writer_exitcode=$?
                    fi
                    if [[ $exitcode -ne 0 ]]; then
                        rm -f "$fifoname" >/dev/null 2>&1 || true
                        handleError "PXEOS_STAGE=capture CODE=CAPTURE_PARTCLONE_FAILED REASON=partition_${part_number}_${fstype}"
                    fi
                    if [[ $progress_decoder -ne 0 ]]; then
                        rm -f "$fifoname" >/dev/null 2>&1 || true
                        handleError "PXEOS_STAGE=capture CODE=CAPTURE_PROGRESS_FAILED REASON=partclone_stderr_decoder_failed"
                    fi
                    if [[ $writer_exitcode -ne 0 ]]; then
                        rm -f "$fifoname" >/dev/null 2>&1 || true
                        handleError "PXEOS_STAGE=capture CODE=CAPTURE_PIPELINE_FAILED REASON=storage_writer_or_compressor_failed"
                    fi
                    mv "${imgpart}.000" "$imgpart" >/dev/null 2>&1 || handleError "PXEOS_STAGE=capture CODE=CAPTURE_ARTIFACT_FINALIZE_FAILED REASON=unable_to_finalize_image_artifact"
                    rootpxe_console_message INFO 'Image captured.'
                    debugPause
                    ;;
            esac
            ;;
    esac
    rootpxe_partition_progress_item "d${disk_number}:p${part_number}" completed 100 "抓取完成"
    rootpxe_partition_progress_clear_current_item
    rm -rf $fifoname >/dev/null 2>&1
}
restorePartition() {
    local part="$1"
    local disk_number="$2"
    local imagePath="$3"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local part_number=0
    [[ $imgType == dd ]] || getPartitionNumber "$part"
    if [[ $imgPartitionType != all && $imgPartitionType != $part_number ]]; then
        rootpxe_console_message INFO "Skipping partition: $part ($part_number)."
        debugPause
        return
    fi
    local imgpart=""
    local ebrfilename=""
    local disk=""
    local parttype=""
    local progress_key=""
    local israw=0
    if [[ $imgType == "dd" ]]; then
        israw=1
    fi
    getDiskFromPartition "$part" "$israw"
    if [[ $imgType == dd ]]; then
        part_number=0
        progress_key="d${disk_number}:disk"
    else
        progress_key="d${disk_number}:p${part_number}"
    fi
    getPartType "$part"
    case $parttype in
        5|f|85|0x5|0xf|0x85)
            rootpxe_console_message INFO 'Not deploying extended partition content.'
            rootpxe_partition_progress_item "$progress_key" skipped - "扩展分区容器"
            runPartprobe "$disk"
            return
            ;;
    esac
    rootpxe_console_message INFO "Processing partition: $part ($part_number)."
    debugPause
    case $imgType in
        dd)
            imgpart="$imagePath"
            ;;
        n|mps|mpa)
            case $osid in
                [1-2])
                    [[ -f $imagePath ]] && imgpart="$imagePath" || imgpart="$imagePath/d${disk_number}p${part_number}.img"
                    ;;
                4|8|50|51|99)
                    imgpart="$imagePath/d${disk_number}p${part_number}.img"
                    ;;
                [5-7]|9|10|11)
                    imgpart="$imagePath/d${disk_number}p${part_number}.img"
                    ;;
            esac
            ;;
        *)
            handleError "Invalid Image Type $imgType (${FUNCNAME[0]})\n   Args Passed: $*"
            ;;
    esac
    ls $imgpart >/dev/null 2>&1
    if [[ ! $? -eq 0 ]]; then
        EBRFileName "$imagePath" "$disk_number" "$part_number"
        if [[ -e $ebrfilename ]]; then
            rootpxe_console_message INFO 'Not deploying extended partition content.'
        else
            rootpxe_console_message WARN "Partition file is missing: $imgpart."
        fi
        rootpxe_partition_progress_item "$progress_key" skipped - "没有可写入的分区镜像"
        runPartprobe "$disk"
        return
    fi
    rootpxe_partition_progress_restore_key="$progress_key"
    rootpxe_partition_progress_item "$rootpxe_partition_progress_restore_key" preparing 0 "准备写入"
    writeImage "$imgpart" "$part"
    if [[ $imgType == dd ]]; then
        rootpxe_partition_progress_item "$rootpxe_partition_progress_restore_key" completed 100 "整盘写入完成"
        rootpxe_partition_progress_clear_current_item
        unset rootpxe_partition_progress_restore_key
    else
        rootpxe_partition_progress_item "$rootpxe_partition_progress_restore_key" finalizing 100 "写入完成，等待后续处理"
        rootpxe_partition_progress_last_restored_key="$rootpxe_partition_progress_restore_key"
        unset rootpxe_partition_progress_restore_key
    fi
    runPartprobe "$disk"
    resetFlag "$part"
}
runFixparts() {
    local disk="$1"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    echo
    dots "Attempting fixparts"
    fixparts $disk </usr/share/pxeos/lib/EOFFIXPARTS >/dev/null 2>&1
    case $? in
        0)
            echo "Done"
            ;;
        *)
            echo "Failed"
            debugPause
            handleError "Could not fix partition layout (${FUNCNAME[0]})\n   Args Passed: $*" "yes"
            ;;
    esac
    debugPause
    runPartprobe "$disk"
}
killStatusReporter() {
    [[ -z ${statusReporter:-} ]] && return
    local reporter_pid=$statusReporter
    statusReporter=''
    kill "$reporter_pid" >/dev/null 2>&1 || true
    wait "$reporter_pid" >/dev/null 2>&1 || true
    [[ ${rootpxe_capture_direct:-no} == yes ]] || debugPause
}
prepareResizeDownloadPartitions() {
    local disk="$1"
    local disk_number="$2"
    local imagePath="$3"
    local osid="$4"
    local imgPartitionType="$5"
    [[ -z $disk ]] && handleError "No disk passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $disk_number ]] && handleError "No disk number passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $osid ]] && handleError "No osid passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No image partition type  passed (${FUNCNAME[0]})\n   Args Passed: $*"
    if [[ $nombr -eq 1 ]]; then
        rootpxe_console_message INFO 'Skipping partition preparation.'
        debugPause
        return
    fi
    restorePartitionTablesAndBootLoaders "$disk" "$disk_number" "$imagePath" "$osid" "$imgPartitionType"
    local do_fill=0
    fillDiskWithPartitionsIsOK "$disk" "$imagePath" "$disk_number"
    majorDebugEcho "Filling disk = $do_fill"
    dots "Attempting to expand/fill partitions"
    if [[ $do_fill -eq 0 ]]; then
        echo "Failed"
        debugPause
        handleError "Fatal Error: Could not resize partitions (${FUNCNAME[0]})\n   Args Passed: $*"
    fi
    fillDiskWithPartitions "$disk" "$imagePath" "$disk_number"
    echo "Done"
    debugPause
    runPartprobe "$disk"
}
# $1 is the disks
# $2 is the image path
# $3 is the image partition type (either all or partition number)
rootpxe_expansion_fixed_partitions() {
    local fixed_partitions="$1" schema_file="${originalSchemaFile:-}" resolved_file="${rootpxe_resolved_layout_file:-}"
    local expanded_partitions candidate filtered=""
    [[ -n $fixed_partitions && -r $schema_file && -r $resolved_file ]] || { printf '%s' "$fixed_partitions"; return 0; }
    command -v jq >/dev/null 2>&1 || { printf '%s' "$fixed_partitions"; return 0; }

    # 仅从已验证的布局中找出实际扩大过的叶子物理分区。MBR extended
    # 容器是由逻辑分区派生的边界，不是可恢复的分区内容，不能借此解除
    # fixed 抑制。解析异常时保守地维持捕获期的 fixed 行为。
    expanded_partitions=$(jq -ner --slurpfile schema "$schema_file" --slurpfile resolved "$resolved_file" '
        ($schema[0].partitions // []) as $captured |
        ([$captured[] | select(.kind != "extended") |
          {key:(.number|tostring), value:(.originalSectors // 0)}] | from_entries) as $originals |
        [$resolved[0][]? |
          .number as $number |
          ($originals[($number|tostring)] // null) as $original |
          select((($original|type) == "number") and ((.resolvedSectors|type) == "number") and (.resolvedSectors > $original)) |
          $number] | join(":")
    ' 2>/dev/null) || { printf '%s' "$fixed_partitions"; return 0; }
    [[ -n $expanded_partitions ]] || { printf '%s' "$fixed_partitions"; return 0; }

    for candidate in ${fixed_partitions//:/ }; do
        [[ $candidate =~ ^[1-9][0-9]*$ ]] || { printf '%s' "$fixed_partitions"; return 0; }
        case ":$expanded_partitions:" in
            *":$candidate:"*) ;;
            *) filtered+="${filtered:+:}$candidate" ;;
        esac
    done
    printf '%s' "$filtered"
}

# An authenticated deployment layout has already resolved the final physical
# geometry before any target-disk write.  Internal filesystem growth must use
# that result, rather than the capture-time fixed list: a fixed mode can grow,
# while an original-mode partition can move after an earlier partition grows.
# Return 2 when no deployment layout is active so the legacy restore path can
# retain its capture-time fixed-list behavior.  Any incomplete or malformed
# active layout fails closed.
rootpxe_expansion_active_partitions() {
    local schema_file="${originalSchemaFile:-}" resolved_file="${rootpxe_resolved_layout_file:-}"
    [[ -z $schema_file && -z $resolved_file ]] && return 2
    [[ -r $schema_file && -r $resolved_file ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1

    jq -ner --slurpfile schema "$schema_file" --slurpfile resolved "$resolved_file" '
        ($schema[0].partitions // null) as $captured |
        if ($captured|type) != "array" or ($captured|length) == 0 then error("captured partitions missing") else . end |
        if ([ $captured[] | .number ] | all(type == "number" and . >= 1 and floor == .) | not) then error("captured partition number invalid") else . end |
        if ([ $captured[].number ] | unique | length) != ($captured|length) then error("captured partition number duplicate") else . end |
        ([$captured[] | {key:(.number|tostring), value:.}] | from_entries) as $captured_by_number |
        ($resolved[0] // null) as $resolved |
        if ($resolved|type) != "array" then error("resolved partitions missing") else . end |
        if ([ $resolved[] | .number ] | all(type == "number" and . >= 1 and floor == .) | not) then error("resolved partition number invalid") else . end |
        if ([ $resolved[].number ] | unique | length) != ($resolved|length) then error("resolved partition number duplicate") else . end |
        if ([ $captured[].number ] | sort) != ([ $resolved[].number ] | sort) then error("resolved partition identity mismatch") else . end |
        [ $resolved[] |
          .number as $number |
          ($captured_by_number[($number|tostring)] // error("resolved partition absent from schema")) as $source |
          if $source.kind == "extended" then empty
          elif (($source.originalSectors|type) != "number" or $source.originalSectors <= 0 or $source.originalSectors != ($source.originalSectors|floor)
                or (.resolvedSectors|type) != "number" or .resolvedSectors <= 0 or .resolvedSectors != (.resolvedSectors|floor)) then
              error("resolved leaf geometry invalid")
          elif .resolvedSectors < $source.originalSectors then error("resolved leaf shrinks")
          elif $source.role == "swap" or $source.fs == "swap" or $source.role == "lvm_pv" or $source.fs == "LVM2_member"
             or ((($source.fs // "") == "") and ((($source.typeGuid // "")|ascii_downcase) == "e3c9e316-0b5c-4db8-817d-f92df00215ae" or (($source.typeGuid // "")|ascii_downcase) == "21686148-6449-6e6f-744e-656564454649")) then empty
          elif .resolvedSectors > $source.originalSectors then $number
          else empty
          end
        ] | join(":")
    ' 2>/dev/null
}

rootpxe_expansion_partition_is_listed() {
    local part_number="$1" partition_list="$2"
    [[ $part_number =~ ^[1-9][0-9]*$ ]] || return 1
    case ":$partition_list:" in
        *":$part_number:"*) return 0 ;;
        *) return 1 ;;
    esac
}

# A larger partition is safe only when PXEOS can also grow the filesystem
# after imaging it.  Run this from the authenticated resolved layout before
# requesting a destructive disk permit.
rootpxe_validate_growth_capability() {
    local schema_file="$1" resolved_file="$2" image_path="${3:-}" rows row number fs role uuid recreated_swap logical_sector resizable fs_variant verified_lvm swap_uuid_file recorded_swap_uuid record_count
    [[ -r $schema_file && -r $resolved_file ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    rows=$(jq -r --slurpfile resolved "$resolved_file" '
        . as $schema |
        ($resolved[0] // []) as $resolved |
        .partitions[] as $source |
        ($resolved[] | select(.number == $source.number)) as $actual |
        select($actual.resolvedSectors > $source.originalSectors) |
        # Geometry validation already checked this derived container. It has
        # no filesystem; only its logical members require a grow tool.
        select(($schema.version == 2 and $schema.partitionTable == "mbr" and $source.kind == "extended" and $source.role == "extended_container" and (($source.fs // "") == "") and (($source.artifact // "") == "")) | not) |
        (($schema.lvm // null) as $lvm |
         {number:$source.number,fs:($source.fs // ""),role:($source.role // ""),uuid:($source.uuid // null),recreatedSwap:((($source.kind // "") != "extended") and ($source.fs == "swap") and ($source.role == "swap") and ((($source | has("artifact")) | not) or $source.artifact == "") and (($source.uuid|type) == "string") and (($source.uuid | gsub("[[:space:]]"; "") | length) > 0)),resizable:($source.resizable == true),fsVariant:($source.fsVariant // ""),verifiedLvm:(($source.role == "lvm_pv") and ($source.fs == "LVM2_member") and ($lvm != null) and ($lvm.version == 1) and ($lvm.captureMode == "per_lv") and ($lvm.resizePolicy == "grow_only") and (($lvm.pvs|type) == "array") and (($lvm.vgs|type) == "array") and ([ $lvm.pvs[] | select(.partitionNumber == $source.number) ] | length) == 1 and ($lvm as $all | ([ $all.pvs[] | select(.partitionNumber == $source.number) ] | .[0]) as $pv | ([ $all.vgs[] | select(.uuid == $pv.vgUuid and .pvPartitionNumbers == [$source.number]) ] | length) == 1)),logicalSectorBytes:($schema.logicalSectorBytes // null)}) | @json
    ' "$schema_file") || return 1
    while IFS= read -r row; do
        [[ -n $row ]] || continue
        number=$(jq -er '.number | if type == "number" and . >= 1 and floor == . then tostring else error("number") end' <<<"$row") || return 1
        fs=$(jq -er '.fs | strings' <<<"$row") || return 1
        role=$(jq -er '.role | strings' <<<"$row") || return 1
        resizable=$(jq -r '.resizable == true' <<<"$row") || return 1
        fs_variant=$(jq -r '.fsVariant | strings' <<<"$row") || return 1
        verified_lvm=$(jq -r '.verifiedLvm == true' <<<"$row") || return 1
        logical_sector=$(jq -r '.logicalSectorBytes | if type == "number" and floor == . and . > 0 then tostring else "" end' <<<"$row") || return 1
        [[ -n $number ]] || continue
        if [[ $fs == swap || $role == swap ]]; then
            recreated_swap=$(jq -r '.recreatedSwap == true' <<<"$row") || return 1
            [[ $recreated_swap == true ]] || return 1
            uuid=$(jq -er '.uuid | strings' <<<"$row") || return 1
            command -v mkswap >/dev/null 2>&1 || return 1
            [[ -n $image_path ]] || return 1
            swap_uuid_file="$image_path/d1.original.swapuuids"
            [[ -r $swap_uuid_file ]] || return 1
            record_count=$(awk -v number="$number" '$1 == number || $1 == "a" number { count++ } END { print count + 0 }' "$swap_uuid_file") || return 1
            [[ $record_count == 1 ]] || return 1
            recorded_swap_uuid=$(awk -v number="$number" '$1 == number || $1 == "a" number { print $2; exit }' "$swap_uuid_file") || return 1
            [[ $recorded_swap_uuid == "$uuid" ]] || return 1
            continue
        fi
        [[ $resizable == true ]] || return 1
        case "$fs:$role" in
            ext2:*|ext3:*|ext4:*) command -v resize2fs >/dev/null 2>&1 && command -v e2fsck >/dev/null 2>&1 || return 1 ;;
            ntfs:*) command -v ntfsresize >/dev/null 2>&1 || return 1 ;;
            btrfs:*) command -v btrfs >/dev/null 2>&1 || return 1 ;;
            f2fs:*) command -v resize.f2fs >/dev/null 2>&1 || return 1 ;;
            # pxeosfatgrow validates and edits FAT BPB fields in 512-byte
            # sectors.  This is a source-schema capability gate before the
            # permit; the post-restore FAT diagnostic remains authoritative
            # for BPB and filesystem consistency.
            vfat:*|fat:*) [[ $fs_variant == FAT32 && $logical_sector == 512 ]] && command -v findmnt >/dev/null 2>&1 && command -v fsck.fat >/dev/null 2>&1 && command -v pxeosfatgrow >/dev/null 2>&1 || return 1 ;;
            xfs:*) command -v xfs_growfs >/dev/null 2>&1 || return 1 ;;
            LVM2_member:lvm_pv) [[ $verified_lvm == true ]] || return 1 ;;
            *) return 1 ;;
        esac
    done <<<"$rows"
    return 0
}

# Validate payload availability before any target-table write.  A missing
# partition image must never be converted into the historical silent skip.


performRestore() {
    local disks="$1"
    local disk=""
    local imagePath="$2"
    local imgPartitionType="$3"
    [[ -z $disks ]] && handleError "No disks passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imagePath ]] && handleError "No image path passed (${FUNCNAME[0]})\n   Args Passed: $*"
    [[ -z $imgPartitionType ]] && handleError "No partition type passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk_number=1
    local part_number=0
    local restoreparts=""
    local sfdiskoriginalpartitionfilename=""
    local expansion_fixed_size_partitions expansion_partitions="" expansion_plan_active=no expansion_plan_status
    expansion_fixed_size_partitions=$(rootpxe_expansion_fixed_partitions "$fixed_size_partitions")
    if [[ $imgType =~ [Nn] ]]; then
        if expansion_partitions=$(rootpxe_expansion_active_partitions); then
            expansion_plan_status=0
        else
            expansion_plan_status=$?
        fi
        case $expansion_plan_status in
            0) expansion_plan_active=yes ;;
            2) ;;
            *) handleError "Could not determine internal filesystem growth from the validated deployment layout (${FUNCNAME[0]})"; return 1 ;;
        esac
    fi
    [[ $imgType =~ [Nn] ]] && local tmpebrfilename=""
    for disk in $disks; do
        if [[ ${imgType:-} == mpa && ${rootpxe_mpa_permit_is_batch:-no} == yes ]]; then
            rootpxe_activate_disk_permit_binding "$disk" deploy_write || handleError "Disk permit binding changed before restore (${FUNCNAME[0]})"
        fi
        sfdiskoriginalpartitionfilename=""
        sfdiskOriginalPartitionFileName "$imagePath" "$disk_number"
        getValidRestorePartitions "$disk" "$disk_number" "$imagePath" "$restoreparts"
        [[ -z $restoreparts ]] && handleError "No image file(s) found that would match the partition(s) to be restored (${FUNCNAME[0]})\n   Args Passed: $*"
        for restorepart in $restoreparts; do
            getPartitionNumber "$restorepart"
            [[ $imgType =~ [Nn] ]] && tmpEBRFileName "$disk_number" "$part_number"
            restorePartition "$restorepart" "$disk_number" "$imagePath"
            [[ $imgType =~ [Nn] ]] && restoreEBR "$restorepart" "$tmpebrfilename"
            if [[ $imgType =~ [Nn] ]]; then
                if [[ $expansion_plan_active == yes ]]; then
                    rootpxe_expansion_partition_is_listed "$part_number" "$expansion_partitions" && expandPartition "$restorepart" "" required
                else
                    expandPartition "$restorepart" "$expansion_fixed_size_partitions"
                fi
            fi
            [[ $osid == +([5-7]) && $imgType =~ [Nn] ]] && fixWin7boot "$restorepart"
            if [[ -n ${rootpxe_partition_progress_last_restored_key:-} ]]; then
                rootpxe_partition_progress_item "$rootpxe_partition_progress_last_restored_key" completed 100 "分区恢复完成"
                rootpxe_partition_progress_clear_current_item
                unset rootpxe_partition_progress_last_restored_key
            fi
        done
        restoreparts=""
        if [[ ! $imgType =~ [Nn] || -z ${rootpxe_resolved_layout_file:-} ]]; then
            rootpxe_console_message INFO "Resetting UUIDs for $disk."
            debugPause
            restoreUUIDInformation "$disk" "$sfdiskoriginalpartitionfilename" "$disk_number" "$imagePath"
        fi
        rootpxe_console_message INFO 'Resetting swap systems.'
        debugPause
        makeAllSwapSystems "$disk" "$disk_number" "$imagePath" "$imgPartitionType"
        let disk_number+=1
    done
}
# Gets the file system identifier.
# $1 is the partition to get.
getFSID() {
    local part="$1"
    [[ -z $part ]] && handleError "No partition passed (${FUNCNAME[0]})\n   Args Passed: $*"
    local disk dump
    fsid=""
    getDiskFromPartition "$part" || return 1
    dump=$(flock "$disk" sfdisk -d "$disk") || return 1
    fsid=$(awk -v part="$part" '$1 == part {
        count++; fields=split($0, row, ",")
        for (i=1; i<=fields; i++) if (row[i] ~ /^[[:space:]]*Id=/) {
            value=row[i]; sub(/^[[:space:]]*Id=/, "", value)
            gsub(/[[:space:]]/, "", value)
            if (value !~ /^[0-9]+$/ || found++) bad=1
        }
      } END { if (count != 1 || found != 1 || bad) exit 1; print value }' <<<"$dump") || { fsid=""; return 1; }
}
# Trims character from string
# $1 The variable to trim
trim() {
    local var="$1"
    var="${var#${var%%[![:space:]]*}}"
    var="${var%${var##*[![:space:]]}}"
    echo -n "$var"
}
# Calculates information
calculate() {
    local expression="$*"
    [[ -n $expression && ${#expression} -le 4096 && $expression =~ ^[0-9[:space:]()+*/.-]+$ && $expression != *[[:cntrl:]]* ]] || return 1
    awk "BEGIN{printf \"%.0f\\n\", ($expression)}"
}
# Calculates information and returns full float
calculate_float() {
    local expression="$*"
    [[ -n $expression && ${#expression} -le 4096 && $expression =~ ^[0-9[:space:]()+*/.-]+$ && $expression != *[[:cntrl:]]* ]] || return 1
    awk "BEGIN{printf \"%f\\n\", ($expression)}"
}

# Managed storage always uses the task-bound helper and local metadata shadow.
rootpxe_source_core_library storage-io.sh || return 1

rootpxe_source_core_library capture-direct.sh || return 1
