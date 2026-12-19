#!/usr/bin/env bash
#
# End-to-end test for k8s-port-lockdown.sh, on a machine also provisioned with
# k3s-node.sh.
#
# Provisions the machine with the ports locked, and then checks from outside
# that the Kubernetes API server and kubelet can't be reached while everything
# that has to keep working does: the cluster itself, pods talking to the API
# server, and applications served over HTTP. Then it unlocks the ports, deploys
# to the cluster from here, and checks that they lock again by themselves, and
# on a reboot.
#
# See tests/README.md for the environment variables this needs.
#
# Set before common.sh is sourced, as in the k3s test.
E2E_SIZE=${E2E_SIZE:-s-2vcpu-4gb-intel s-2vcpu-4gb-amd}

source "$( dirname -- "${BASH_SOURCE[0]}" )/lib/common.sh"

require_commands kubectl timeout
require_env E2E_LETSENCRYPT_EMAIL

e2e_init lockdown

provision_machine <<END
health.sh
k3s-node.sh -y --letsencrypt-email ${E2E_LETSENCRYPT_EMAIL} --letsencrypt-staging
k8s-port-lockdown.sh install --lock
END

# Succeeds if something accepts a TCP connection on port $1 of the machine. A
# port the firewall drops never answers, hence the timeout.
port_answers () {
  timeout 10 bash -c "exec 3<>/dev/tcp/${TEST_MACHINE_FQDN}/$1" 2> /dev/null
}

assert_locked () {
  local port
  for port in 6443 10250; do
    if port_answers "$port"; then
      fail "$1 - port $port answered"
    fi
  done
  # Otherwise a machine that had gone away altogether would pass
  port_answers 22 || fail "$1 - but port 22 doesn't answer either"
  pass "$1"
}

assert_unlocked () {
  local port
  for port in 6443 10250; do
    port_answers "$port" || fail "$1 - nothing answered on port $port"
  done
  pass "$1"
}

# A pod reaches the API server from its own address, which only works if the
# lock allows the pod CIDR. Any HTTP status will do: an unauthenticated request
# is refused, but by the API server. Reading the result back with "kubectl
# logs" goes through the kubelet's port too.
assert_pod_reaches_api () {
  local pod
  pod="api-probe-$( random_suffix )"
  assert_ssh_succeeds "sudo k3s kubectl run $pod --image=curlimages/curl --restart=Never -- \
    curl -sk --retry 5 --max-time 15 -o /dev/null -w 'status=%{http_code}' https://kubernetes.default.svc/version \
    && sudo k3s kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/$pod --timeout=180s" \
    "$1: a pod ran to completion"
  assert_ssh_output "sudo k3s kubectl logs $pod" "status=[1-5][0-9][0-9]" "$1: a pod can reach the API server"
}

wait_for_provisioning UP
wait_for_dns
wait_for_ssh

# --- as provisioned: locked ------------------------------------------------------

assert_locked "the API server and kubelet don't answer from outside"
# They are listening, so it is the lock that stops them being reached
assert_ssh_succeeds "curl -sk -o /dev/null https://localhost:6443/ && curl -sk -o /dev/null https://localhost:10250/" \
  "the API server and kubelet answer on the machine itself"
assert_ssh_output "sudo k8s-port-lockdown status" "^after a reboot: locked" "the lock is set to survive a reboot"
assert_pod_reaches_api "while locked"

# --- unlocked, to deploy from here --------------------------------------------------

assert_ssh_output "sudo k8s-port-lockdown unlock --timeout 15m" "^now: open" "the ports can be unlocked for a time"
assert_unlocked "the API server and kubelet answer from outside once unlocked"

fetch_kubeconfig
deploy_whoami e2e-test
route_whoami_gateway e2e-test

# --- locked again by the timeout ------------------------------------------------------

assert_ssh_output "sudo k8s-port-lockdown unlock --timeout 20s" "^now: open" "unlocking again replaces the timeout"
relocked=""
for _ in {1..12}; do
  sleep 5
  if ssh_machine "sudo k8s-port-lockdown status" 2> /dev/null | grep -q "^now: locked"; then
    relocked=true
    break
  fi
done
[ -n "$relocked" ] || fail "the ports were not locked again after the timeout"
assert_locked "the ports lock again after the timeout"
assert_url_content "http://${TEST_MACHINE_FQDN}/" "^Hostname:" "the workload is still served while locked"

# --- after a reboot ---------------------------------------------------------------------

# Unlocked first, so that it is the reboot that locks them
assert_ssh_output "sudo k8s-port-lockdown unlock" "^now: open" "the ports can be unlocked indefinitely"
boot_id=$( ssh_machine "cat /proc/sys/kernel/random/boot_id" )
echo "Rebooting..."
ssh_machine "sudo systemctl reboot" > /dev/null 2>&1 || true
rebooted=""
for _ in {1..60}; do
  new_boot_id=$( ssh_machine "cat /proc/sys/kernel/random/boot_id" 2> /dev/null ) || new_boot_id=""
  if [ -n "$new_boot_id" ] && [ "$new_boot_id" != "$boot_id" ]; then
    rebooted=true
    break
  fi
  sleep 5
done
[ -n "$rebooted" ] || fail "the machine did not come back after a reboot"
pass "the machine rebooted"

assert_ssh_succeeds "for i in \$(seq 60); do curl -sk -o /dev/null https://localhost:6443/ && curl -sk -o /dev/null https://localhost:10250/ && exit 0; sleep 5; done; exit 1" \
  "k3s is running again after the reboot"
assert_locked "the ports are locked again after a reboot"
assert_url_content "http://${TEST_MACHINE_FQDN}/" "^Hostname:" "the workload is served after a reboot"
assert_pod_reaches_api "after a reboot"
