timestamp_lines() {
    TZ=UTC awk '{
        print strftime("%Y-%m-%dT%H:%M:%SZ"), $0
        fflush()
    }'
}

report_environment() {
    local scope=$1 field
    shift
    printf '%s environment\n' "$scope"
    if [[ -r /etc/os-release ]]; then
        awk -F= '$1 == "PRETTY_NAME" {gsub(/^"|"$/, "", $2); print "OS: " $2}' /etc/os-release
    fi
    printf 'Kernel and architecture: '
    uname -srmo
    awk -F ': *' '/^model name[[:space:]]*:/ {print "CPU model: " $2; exit}' /proc/cpuinfo
    printf 'Logical CPUs available: %s\n' "$(nproc)"
    awk '/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/ {print}' /proc/meminfo
    for field in cpu.max cpuset.cpus.effective memory.max memory.swap.max; do
        if [[ -r /sys/fs/cgroup/$field ]]; then
            printf 'Cgroup %s: %s\n' "$field" "$(<"/sys/fs/cgroup/$field")"
        fi
    done
    printf 'Disk capacity and free space\n'
    df -hP -- "$@"
}
