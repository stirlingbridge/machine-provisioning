#!/usr/bin/env bash
#
# k8s-port-lockdown.sh -- block and unblock access from other machines to the
# Kubernetes API server (6443) and kubelet (10250) ports.
#
# Provisioning runs "install", which puts this script on the machine as
# /usr/local/sbin/k8s-port-lockdown, for use from then on as:
#
#   sudo k8s-port-lockdown lock
#   sudo k8s-port-lockdown unlock --timeout 30m
#   sudo k8s-port-lockdown status
#
# Usage:
#   k8s-port-lockdown.sh install [--lock [<lock options>]]
#   k8s-port-lockdown.sh lock [--allow <cidr>]... [--ports <port>[,<port>...]]
#                             [--kubeconfig <path>] [--no-detect]
#   k8s-port-lockdown.sh unlock [--timeout <duration>]
#   k8s-port-lockdown.sh status
#
#   install        Install this script and the systemd service that restores
#                  the lock at boot. The ports are left as they are, unless
#                  --lock is given.
#     --lock       Lock the ports too. The cluster has to be running, so in a
#                  list of provisioning scripts put this after k3s-node.sh.
#   lock           Drop connections to the ports from anywhere but this
#                  machine, the cluster's own pods and nodes, and --allow.
#                  Connections already open are cut off. With no options, the
#                  last lock is put back as it was, including its --allow list;
#                  with any option, the rules are made afresh.
#     --allow      Another address or CIDR, IPv4 or IPv6, to let in. May be
#                  repeated.
#     --ports      TCP ports to block (default 6443,10250).
#     --kubeconfig Kubeconfig used to ask the cluster for its pod CIDRs and node
#                  addresses (default /etc/rancher/k3s/k3s.yaml).
#     --no-detect  Don't ask the cluster. Pods lose access to the API server
#                  unless their CIDR is given with --allow.
#   unlock         Remove the block until the next lock or reboot.
#     --timeout    Lock again after this long, e.g. 30m or 2h.
#   status         Show whether the ports are locked, now and after a reboot.
#
# A locked machine stays locked over a reboot, and an unlocked one is locked
# again by a reboot. To give up locking altogether, remove
# /etc/k8s-port-lockdown/rules.nft and then unlock.
#
# The rules are an nftables table of their own (inet k8s_port_lockdown), so
# those of k3s, docker and harden.sh are left alone, and only this table is
# saved for the next boot. ssh is never affected.
#
# Environment:
#   K8S_LOCKDOWN_PORTS   Default for --ports.
#   K8S_LOCKDOWN_ALLOW   Space-separated addresses to add to the --allow list.
#
if [[ -n "${MACHINE_SCRIPT_DEBUG:-}" ]]; then
    set -x
fi

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

set -euo pipefail  ## https://vaneyckt.io/posts/safer_bash_scripts_with_set_euxo_pipefail/

TABLE="k8s_port_lockdown"
INSTALL_PATH=/usr/local/sbin/k8s-port-lockdown
RULES_FILE=/etc/k8s-port-lockdown/rules.nft
SERVICE=k8s-port-lockdown.service
SERVICE_FILE=/etc/systemd/system/${SERVICE}
RELOCK_UNIT=k8s-port-relock

COMMAND=""
PORTS="${K8S_LOCKDOWN_PORTS:-6443,10250}"
KUBECONFIG_PATH=/etc/rancher/k3s/k3s.yaml
DETECT=true
LOCK_ON_INSTALL=false
TIMEOUT=""
ALLOW=()
read -r -a ALLOW <<< "${K8S_LOCKDOWN_ALLOW:-}"

# Whether any option that shapes the rules was given
LOCK_OPTIONS=false
if [[ -n "${K8S_LOCKDOWN_PORTS:-}${K8S_LOCKDOWN_ALLOW:-}" ]]; then
    LOCK_OPTIONS=true
fi

die() { echo "Error: $*" >&2; exit 1; }
info() { echo "==> $*"; }

# The comment block at the top of this file
usage() {
    awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

parse_args() {
    while (( "$#" )); do
        case $1 in
            install|lock|unlock|status)
                [[ -z "$COMMAND" ]] || die "more than one command given: $COMMAND and $1"
                COMMAND="$1"
                ;;
            --lock)
                LOCK_ON_INSTALL=true
                ;;
            --allow)
                [[ $# -ge 2 ]] || die "--allow requires a value"
                shift; ALLOW+=("$1"); LOCK_OPTIONS=true
                ;;
            --ports)
                [[ $# -ge 2 ]] || die "--ports requires a value"
                shift; PORTS="$1"; LOCK_OPTIONS=true
                ;;
            --kubeconfig)
                [[ $# -ge 2 ]] || die "--kubeconfig requires a value"
                shift; KUBECONFIG_PATH="$1"; LOCK_OPTIONS=true
                ;;
            --no-detect)
                DETECT=false; LOCK_OPTIONS=true
                ;;
            --timeout)
                [[ $# -ge 2 ]] || die "--timeout requires a value"
                shift; TIMEOUT="$1"
                [[ -n "$TIMEOUT" ]] || die "--timeout requires a value"
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                # Not ignored: a mistyped option here could leave ports open
                die "unrecognized argument: $1 (try --help)"
                ;;
        esac
        shift
    done

    [[ -n "$COMMAND" ]] || { usage; exit 1; }
    if [[ "$LOCK_ON_INSTALL" == "true" && "$COMMAND" != "install" ]]; then
        die "--lock only applies to install"
    fi
    if [[ -n "$TIMEOUT" && "$COMMAND" != "unlock" ]]; then
        die "--timeout only applies to unlock"
    fi
    if [[ "$LOCK_OPTIONS" == "true" ]]; then
        case $COMMAND in
            unlock|status) die "--allow, --ports, --kubeconfig and --no-detect don't apply to $COMMAND" ;;
            install) [[ "$LOCK_ON_INSTALL" == "true" ]] || die "lock options given to install without --lock" ;;
        esac
    fi
    [[ "$PORTS" =~ ^[0-9]+(,[0-9]+)*$ ]] || die "--ports must be a comma-separated list of port numbers"
    # nft would look a host name up, and allow whatever it resolved to
    local cidr
    for cidr in "${ALLOW[@]}"; do
        [[ "$cidr" =~ ^[0-9a-fA-F:.]+(/[0-9]+)?$ ]] || die "not an address or CIDR: $cidr"
    done
}

# Ask the cluster which addresses must keep access, and add them to ALLOW:
#   * pod CIDRs       - in-cluster clients reach the API server from a pod IP,
#                       and metrics-server the kubelet
#   * node addresses  - the API server to the kubelet, and hostNetwork pods
# The service CIDR is left out because service addresses are only ever
# destinations, so no packet comes from one.
detect_cluster_sources() {
    command -v kubectl > /dev/null || die "kubectl not found; use --no-detect with --allow"
    [[ -r "$KUBECONFIG_PATH" ]] \
        || die "can't read $KUBECONFIG_PATH; use --kubeconfig, or --no-detect with --allow"

    local query='{range .items[*]}{range .spec.podCIDRs[*]}{@}{"\n"}{end}'
    query+='{range .status.addresses[?(@.type=="InternalIP")]}{.address}{"\n"}{end}{end}'
    local out
    out=$(kubectl --kubeconfig "$KUBECONFIG_PATH" --request-timeout=15s get nodes -o jsonpath="$query") \
        || die "could not ask the cluster for its addresses; use --no-detect with --allow"

    local found=()
    mapfile -t found < <(sort -u <<< "$out" | sed '/^$/d')
    # A node has no pod CIDR until the cluster has finished starting. Locking
    # without it would cut every pod off from the API server.
    grep -q / <<< "$out" || die "the cluster has not assigned any pod CIDRs (yet?); use --no-detect with --allow"
    info "allowing the cluster's own addresses: ${found[*]}"
    ALLOW+=("${found[@]}")
}

set_elements() {
    local IFS=','
    if (( $# > 0 )); then
        echo "elements = { $* }"
    fi
}

write_rules() {
    local cidr allow_v4=() allow_v6=()
    for cidr in "${ALLOW[@]}"; do
        if [[ "$cidr" == *:* ]]; then
            allow_v6+=("$cidr")
        else
            allow_v4+=("$cidr")
        fi
    done

    mkdir -p "$(dirname "$RULES_FILE")"
    local new_rules="${RULES_FILE}.new"
    # Drop is final in nftables whatever other tables accept, while accept only
    # ends this chain, so this can take access away but never grant it.
    #
    # There is deliberately no exception for established connections, so that
    # locking cuts off whoever is connected.
    cat > "$new_rules" <<RULES
#!/usr/sbin/nft -f
# Managed by k8s-port-lockdown -- changes will be overwritten

table inet ${TABLE}
delete table inet ${TABLE}

table inet ${TABLE} {
    set allow_v4 {
        type ipv4_addr
        flags interval
        auto-merge
        $(set_elements "${allow_v4[@]}")
    }

    set allow_v6 {
        type ipv6_addr
        flags interval
        auto-merge
        $(set_elements "${allow_v6[@]}")
    }

    chain input {
        type filter hook input priority filter - 10; policy accept;

        iifname "lo" accept
        ip saddr @allow_v4 accept
        ip6 saddr @allow_v6 accept
        tcp dport { ${PORTS} } drop
    }
}
RULES
    nft -c -f "$new_rules" || { rm -f "$new_rules"; die "nft rejected the rules"; }
    mv "$new_rules" "$RULES_FILE"
}

is_locked() {
    nft list table inet "$TABLE" > /dev/null 2>&1
}

cancel_relock() {
    if systemctl is-active --quiet "${RELOCK_UNIT}.timer"; then
        info "cancelling the pending automatic lock"
        systemctl stop "${RELOCK_UNIT}.timer"
    fi
}

do_install() {
    if ! command -v nft > /dev/null; then
        apt -y update
        apt -y install nftables
    fi

    # combine.sh deletes what it downloads once it has run, so keep a copy
    if ! [[ "$0" -ef "$INSTALL_PATH" ]]; then
        install -m 755 -o root -g root "$0" "$INSTALL_PATH"
    fi

    # Runs before the network is up, like nftables.service, and after it because
    # its configuration file normally starts by flushing every table.
    cat > "$SERVICE_FILE" <<UNIT
# Managed by k8s-port-lockdown -- changes will be overwritten
[Unit]
Description=Block Kubernetes ports from other machines
Documentation=file:${INSTALL_PATH}
ConditionPathExists=${RULES_FILE}
DefaultDependencies=no
After=nftables.service
Wants=network-pre.target
Before=network-pre.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f ${RULES_FILE}

[Install]
WantedBy=sysinit.target
UNIT
    systemctl daemon-reload
    systemctl enable "$SERVICE"
    info "installed $INSTALL_PATH"

    if [[ "$LOCK_ON_INSTALL" == "true" ]]; then
        do_lock
    fi
}

do_lock() {
    systemctl is-enabled --quiet "$SERVICE" 2> /dev/null \
        || die "$SERVICE is not enabled, so the lock would not survive a reboot; run the install command first"

    if [[ "$LOCK_OPTIONS" == "true" || ! -e "$RULES_FILE" ]]; then
        if [[ "$DETECT" == "true" ]]; then
            detect_cluster_sources
        fi
        write_rules
    else
        info "putting back the last lock"
    fi
    nft -f "$RULES_FILE"
    cancel_relock
    do_status
}

do_unlock() {
    if [[ -n "$TIMEOUT" && ! -e "$RULES_FILE" ]]; then
        die "there is no lock to put back after the timeout; run the lock command first"
    fi
    cancel_relock
    # Before unlocking, so that the ports are never open without it
    if [[ -n "$TIMEOUT" ]]; then
        if ! systemd-run --quiet --collect --unit="$RELOCK_UNIT" --on-active="$TIMEOUT" \
                --timer-property=AccuracySec=1s --description="Lock the Kubernetes ports again" \
                /usr/sbin/nft -f "$RULES_FILE"; then
            nft -f "$RULES_FILE"
            die "could not schedule the automatic lock, so the ports are locked"
        fi
        info "the ports will be locked again in $TIMEOUT"
    fi
    if is_locked; then
        nft delete table inet "$TABLE"
    fi
    do_status
}

do_status() {
    local after_boot="open"
    if [[ -e "$RULES_FILE" ]] && systemctl is-enabled --quiet "$SERVICE" 2> /dev/null; then
        after_boot="locked"
    fi
    if is_locked; then
        echo "now: locked"
    else
        echo "now: open"
    fi
    echo "after a reboot: $after_boot"
    if systemctl is-active --quiet "${RELOCK_UNIT}.timer"; then
        systemctl list-timers --no-pager "${RELOCK_UNIT}.timer"
    fi
    if is_locked; then
        nft list table inet "$TABLE"
    fi
}

parse_args "$@"

# Provisioning runs this as an ordinary user who has sudo
if [[ "$(id -u)" -ne 0 ]]; then
    exec sudo --preserve-env=MACHINE_SCRIPT_DEBUG,K8S_LOCKDOWN_PORTS,K8S_LOCKDOWN_ALLOW \
        bash "$(readlink -f "$0")" "$@"
fi

"do_${COMMAND}"
