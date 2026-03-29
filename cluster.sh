#!/opt/homebrew/bin/bash
# =============================================================
# TenantFlow — Cluster Manager
# Usage:
#   ./cluster.sh start    — start VMs + health check
#   ./cluster.sh stop     — drain + stop VMs safely
#   ./cluster.sh rebuild  — destroy + recreate + full setup
#   ./cluster.sh status   — show cluster health
# =============================================================

set -e

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log()    { echo -e "${GREEN}[✓]${NC} $1"; }
warn()   { echo -e "${YELLOW}[→]${NC} $1"; }
err()    { echo -e "${RED}[✗]${NC} $1"; }
info()   { echo -e "    $1"; }
header() { echo -e "\n${BLUE}══════════════════════════════════════${NC}"; echo -e "${BLUE}  $1${NC}"; echo -e "${BLUE}══════════════════════════════════════${NC}\n"; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ── Guard ────────────────────────────────────────────────────
if [[ "$1" != "start" && "$1" != "stop" && "$1" != "rebuild" && "$1" != "status" ]]; then
  echo ""
  echo "  Usage: ./cluster.sh [start|stop|rebuild|status]"
  echo ""
  echo "  start    — boot VMs, wait for Ready, refresh kubeconfig"
  echo "  stop     — drain nodes, stop VMs safely"
  echo "  rebuild  — destroy + recreate VMs + full Ansible setup"
  echo "  status   — show nodes, pods, taints"
  echo ""
  exit 1
fi

# ============================================================
#  STOP
# ============================================================
stop_cluster() {
  header "TenantFlow — Safe Cluster Shutdown"

  RUNNING=$(multipass list --format csv | grep -i running | awk -F',' '{print $1}')
  if [ -z "$RUNNING" ]; then
    warn "No running VMs found."; exit 0
  fi

  warn "Cordoning worker nodes..."
  for NODE in worker1 worker2; do
    if multipass list | grep -q "$NODE.*Running"; then
      multipass exec master -- bash -c "
        export KUBECONFIG=/home/ubuntu/.kube/config
        kubectl cordon $NODE &>/dev/null || true
      " 2>/dev/null && log "Cordoned $NODE" || warn "Skipped $NODE"
    fi
  done

  warn "Draining worker nodes (grace period 30s)..."
  for NODE in worker1 worker2; do
    if multipass list | grep -q "$NODE.*Running"; then
      multipass exec master -- bash -c "
        export KUBECONFIG=/home/ubuntu/.kube/config
        kubectl drain $NODE \
          --ignore-daemonsets \
          --delete-emptydir-data \
          --force \
          --grace-period=30 \
          --timeout=60s 2>/dev/null || true
      " && log "Drained $NODE" || warn "Drain warnings on $NODE (safe)"
    fi
  done

  warn "Stopping VMs (workers first)..."
  for VM in worker1 worker2; do
    multipass list | grep -q "$VM.*Running" && multipass stop "$VM" && log "Stopped $VM" || warn "$VM already stopped"
  done
  sleep 2
  multipass list | grep -q "master.*Running" && multipass stop master && log "Stopped master" || warn "master already stopped"

  echo ""
  multipass list
  log "Shutdown complete. Good night! 🌙"
  echo -e "\n  Tomorrow: ./cluster.sh start\n"
}

# ============================================================
#  START
# ============================================================
start_cluster() {
  header "TenantFlow — Cluster Startup"

  warn "Starting master..."
  multipass start master && log "master started (192.168.2.2)"
  sleep 5

  warn "Starting workers..."
  multipass start worker1 worker2
  log "worker1 started (192.168.2.4)"
  log "worker2 started (192.168.2.3)"

  warn "Verifying static IPs..."
  for VM in master worker1 worker2; do
    ACTUAL=$(multipass exec "$VM" -- hostname -I 2>/dev/null | awk '{print $1}')
    log "$VM → $ACTUAL"
  done

  warn "Waiting for API server..."
  RETRIES=24
  until multipass exec master -- bash -c "
    export KUBECONFIG=/home/ubuntu/.kube/config
    kubectl get nodes &>/dev/null
  " 2>/dev/null; do
    RETRIES=$((RETRIES - 1))
    [ $RETRIES -eq 0 ] && err "API server timed out. Run: multipass shell master" && exit 1
    info "Retrying in 5s... ($RETRIES left)"
    sleep 5
  done
  log "API server is up"

  warn "Uncordoning workers..."
  for NODE in worker1 worker2; do
    multipass exec master -- bash -c "
      export KUBECONFIG=/home/ubuntu/.kube/config
      kubectl uncordon $NODE 2>/dev/null || true
    " && log "Uncordoned $NODE"
  done

  warn "Waiting for all nodes Ready..."
  RETRIES=24
  until multipass exec master -- bash -c "
    export KUBECONFIG=/home/ubuntu/.kube/config
    [ \"\$(kubectl get nodes --no-headers | grep -c ' Ready ')\" -eq 3 ]
  " 2>/dev/null; do
    RETRIES=$((RETRIES - 1))
    [ $RETRIES -eq 0 ] && warn "Not all Ready — check kubectl get nodes" && break
    info "Waiting... ($RETRIES left)"
    sleep 5
  done
  log "All nodes Ready"

  warn "Refreshing kubeconfig..."
  mkdir -p ~/.kube
  multipass transfer master:/home/ubuntu/.kube/config ~/.kube/config
  log "kubeconfig refreshed"

  echo ""
  kubectl get nodes -o wide
  echo ""
  warn "Re-apply taints if needed:"
  info "kubectl taint node worker1 tenant=tenant-a:NoSchedule --overwrite"
  info "kubectl taint node worker2 tenant=tenant-b:NoSchedule --overwrite"
  echo ""
  log "Cluster ready. Good morning! ☀️"
}

# ============================================================
#  STATUS
# ============================================================
cluster_status() {
  header "TenantFlow — Cluster Status"

  warn "VM state:"
  multipass list
  echo ""

  warn "Nodes:"
  kubectl get nodes -o wide 2>/dev/null || err "kubectl not reachable"
  echo ""

  warn "Taints:"
  kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.taints}{"\n"}{end}' 2>/dev/null
  echo ""

  warn "All pods:"
  kubectl get pods -A 2>/dev/null
  echo ""

  warn "Tenant quotas:"
  kubectl get resourcequota -A 2>/dev/null
}

# ============================================================
#  REBUILD
# ============================================================
rebuild_cluster() {
  header "TenantFlow — Full Cluster Rebuild"

  warn "This will DESTROY all VMs and rebuild from scratch."
  read -p "  Type 'yes' to continue: " CONFIRM
  if [[ "$CONFIRM" != "yes" ]]; then
    warn "Aborted."; exit 0
  fi

  # ── Destroy ────────────────────────────────────────────────
  warn "Destroying VMs..."
  multipass delete master worker1 worker2 2>/dev/null || true
  multipass purge
  log "VMs destroyed"

  # ── Recreate ───────────────────────────────────────────────
  warn "Creating VMs..."
  multipass launch --name master  --cpus 2 --memory 2G --disk 10G
  multipass launch --name worker1 --cpus 1 --memory 1536M --disk 8G
  multipass launch --name worker2 --cpus 1 --memory 1536M --disk 8G
  log "VMs created"

  # ── Inject SSH keys ────────────────────────────────────────
  warn "Injecting SSH keys..."
  KEY_PATH="$HOME/.ssh/multipass_k8s"
  if [ ! -f "$KEY_PATH" ]; then
    ssh-keygen -t ed25519 -f "$KEY_PATH" -N "" -C "multipass-k8s"
  fi
  PUB_KEY=$(cat "${KEY_PATH}.pub")
  for VM in master worker1 worker2; do
    multipass exec "$VM" -- bash -c "
      mkdir -p ~/.ssh && chmod 700 ~/.ssh
      echo '$PUB_KEY' >> ~/.ssh/authorized_keys
      chmod 600 ~/.ssh/authorized_keys
    "
    log "SSH key injected: $VM"
  done

  # ── Helper: write inventory from current multipass IPs ───────
  write_inventory() {
    local M_IP W1_IP W2_IP
    M_IP=$(multipass info master  | grep IPv4 | awk '{print $2}')
    W1_IP=$(multipass info worker1 | grep IPv4 | awk '{print $2}')
    W2_IP=$(multipass info worker2 | grep IPv4 | awk '{print $2}')
    # Write SSH wrapper scripts for each VM
    for VM_NAME in master worker1 worker2; do
      cat > "$SCRIPT_DIR/ssh_${VM_NAME}.sh" << SSHEOF
#!/bin/bash
exec multipass exec ${VM_NAME} -- bash -c "exec socat STDIO TCP:\$1:\$2"
SSHEOF
      chmod +x "$SCRIPT_DIR/ssh_${VM_NAME}.sh"
    done

    cat > "$SCRIPT_DIR/inventory.ini" << EOF
[master]
master ansible_host=${M_IP} ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/multipass_k8s ansible_ssh_common_args='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyCommand="${SCRIPT_DIR}/ssh_master.sh %h %p"'

[workers]
worker1 ansible_host=${W1_IP} ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/multipass_k8s ansible_ssh_common_args='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyCommand="${SCRIPT_DIR}/ssh_worker1.sh %h %p"'
worker2 ansible_host=${W2_IP} ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/multipass_k8s ansible_ssh_common_args='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyCommand="${SCRIPT_DIR}/ssh_worker2.sh %h %p"'

[all:vars]
ansible_python_interpreter=/usr/bin/python3
EOF
    log "inventory.ini → master=$M_IP worker1=$W1_IP worker2=$W2_IP"
  }

  # ── Helper: clear stale SSH known_hosts for all VM IPs ───────
  clear_known_hosts() {
    for VM in master worker1 worker2; do
      local IP
      IP=$(multipass info "$VM" 2>/dev/null | grep IPv4 | awk '{print $2}')
      [ -n "$IP" ] && ssh-keygen -R "$IP" 2>/dev/null || true
    done
    # Also clear by hostname
    for HOST in master worker1 worker2; do
      ssh-keygen -R "$HOST" 2>/dev/null || true
    done
  }

  # ── Helper: accept new SSH host keys ─────────────────────────
   accept_host_keys() {
    warn "Ensuring SSH daemon is running on all VMs..."
    for VM in master worker1 worker2; do
      multipass exec "$VM" -- bash -c "
        sudo systemctl enable ssh 2>/dev/null || true
        sudo systemctl start ssh 2>/dev/null || true
      " 2>/dev/null || true
      log "sshd ensured: $VM"
    done
    sleep 8

    warn "Accepting SSH host keys..."
    for VM in master worker1 worker2; do
      local IP
      IP=$(multipass info "$VM" 2>/dev/null | grep IPv4 | awk '{print $2}')
      if [ -n "$IP" ]; then
        ssh-keygen -R "$IP" 2>/dev/null || true
        local RETRIES=20
        until ssh -o StrictHostKeyChecking=no \
                  -o ConnectTimeout=8 \
                  -o BatchMode=yes \
                  -i "$KEY_PATH" ubuntu@"$IP" \
                  echo "SSH OK: $VM ($IP)" 2>/dev/null; do
          RETRIES=$((RETRIES - 1))
          if [ $RETRIES -eq 0 ]; then
            warn "Direct SSH timed out for $VM — Ansible will retry"
            break
          fi
          info "Waiting for SSH on $VM ($IP)... ($RETRIES left)"
          sleep 5
        done
      fi
    done
  }

  # ── Helper: detect MACs and patch site.yml ────────────────────
  patch_macs_in_site_yml() {
    warn "Detecting VM MAC addresses and patching site.yml..."
    local MASTER_MAC WORKER1_MAC WORKER2_MAC
    MASTER_MAC=$(multipass exec master  -- cat /sys/class/net/enp0s1/address 2>/dev/null)
    WORKER1_MAC=$(multipass exec worker1 -- cat /sys/class/net/enp0s1/address 2>/dev/null)
    WORKER2_MAC=$(multipass exec worker2 -- cat /sys/class/net/enp0s1/address 2>/dev/null)

    if [ -z "$MASTER_MAC" ] || [ -z "$WORKER1_MAC" ] || [ -z "$WORKER2_MAC" ]; then
      err "Could not detect MAC addresses. Check VM SSH connectivity."
      exit 1
    fi

    log "master  MAC → $MASTER_MAC"
    log "worker1 MAC → $WORKER1_MAC"
    log "worker2 MAC → $WORKER2_MAC"

    # Detect current IPs to use as static targets
    local MASTER_IP WORKER1_IP WORKER2_IP
    MASTER_IP=$(multipass info master  | grep IPv4 | awk '{print $2}')
    WORKER1_IP=$(multipass info worker1 | grep IPv4 | awk '{print $2}')
    WORKER2_IP=$(multipass info worker2 | grep IPv4 | awk '{print $2}')

    # Patch MACs and target static IPs in site.yml
    sed -i '' \
      -e "s|master:  \"52:54:00:[^\"]*\"|master:  \"${MASTER_MAC}\"|g" \
      -e "s|worker1: \"52:54:00:[^\"]*\"|worker1: \"${WORKER1_MAC}\"|g" \
      -e "s|worker2: \"52:54:00:[^\"]*\"|worker2: \"${WORKER2_MAC}\"|g" \
      -e "s|master:  \"192\.168\.[0-9.]*\"|master:  \"${MASTER_IP}\"|g" \
      -e "s|worker1: \"192\.168\.[0-9.]*\"|worker1: \"${WORKER1_IP}\"|g" \
      -e "s|worker2: \"192\.168\.[0-9.]*\"|worker2: \"${WORKER2_IP}\"|g" \
      "$SCRIPT_DIR/site.yml"

    # Also patch master_ip var in TLS and master plays
    sed -i '' \
      -e "s|master_ip: \"192\.168\.[0-9.]*\"|master_ip: \"${MASTER_IP}\"|g" \
      "$SCRIPT_DIR/site.yml"

    log "site.yml patched with current MACs and IPs"

    # Export for use in later stages
    export STATIC_MASTER_IP="$MASTER_IP"
    export STATIC_WORKER1_IP="$WORKER1_IP"
    export STATIC_WORKER2_IP="$WORKER2_IP"
  }

  # ── Wait for VMs to fully boot ───────────────────────────────
  warn "Waiting 20s for VMs to fully boot..."
  sleep 20

  # ── Install socat on all VMs (needed for SSH proxy) ──────────
  warn "Installing socat on VMs for SSH proxy tunnel..."
  for VM in master worker1 worker2; do
    multipass exec "$VM" -- bash -c "
      sudo apt-get update -qq
      sudo apt-get install -y -qq socat
    " && log "socat installed: $VM" || warn "socat install failed on $VM"
  done

  # ── Get initial IPs and write inventory with ProxyCommand ─────
  warn "Fetching initial VM IPs..."
  write_inventory

  # ── Detect MACs and patch site.yml before static-ip stage ────
  patch_macs_in_site_yml

  # ── Stage 1: Common prerequisites ─────────────────────────────
  warn "Stage 1/6: Common prerequisites..."
  ansible-playbook -i "$SCRIPT_DIR/inventory.ini" "$SCRIPT_DIR/site.yml" --tags common

  # ── Stage 2: Static IP — after this IPs change ────────────────
  warn "Stage 2/6: Static IP configuration..."
  ansible-playbook -i "$SCRIPT_DIR/inventory.ini" "$SCRIPT_DIR/site.yml" --tags static-ip

  # ── IPs may have changed — rewrite inventory with new IPs ──────
  warn "Waiting for VMs to settle after IP change..."
  sleep 20
  write_inventory
  log "Inventory refreshed after static IP stage"

  # ── Stage 3: Master init ──────────────────────────────────────
  warn "Stage 3/6: Master init + Flannel..."
  ansible-playbook -i "$SCRIPT_DIR/inventory.ini" "$SCRIPT_DIR/site.yml" --tags master

  # ── Stage 4: Worker join ──────────────────────────────────────
  warn "Stage 4/6: Worker join..."
  ansible-playbook -i "$SCRIPT_DIR/inventory.ini" "$SCRIPT_DIR/site.yml" --tags workers

  # ── Stage 5: TLS cert fix ─────────────────────────────────────
  warn "Stage 5/6: TLS certificate fix..."
  ansible-playbook -i "$SCRIPT_DIR/inventory.ini" "$SCRIPT_DIR/site.yml" --tags tls

  # ── Stage 6: Session 1 resources ─────────────────────────────
  warn "Stage 6/6: Session 1 resources..."
  ansible-playbook -i "$SCRIPT_DIR/inventory.ini" "$SCRIPT_DIR/site.yml" --tags session1

  # ── Final kubeconfig refresh ───────────────────────────────────
  warn "Refreshing kubeconfig..."
  mkdir -p ~/.kube
  MASTER_IP=$(multipass info master | grep IPv4 | awk '{print $2}')
  multipass transfer master:/home/ubuntu/.kube/config ~/.kube/config
  log "kubeconfig refreshed"

  echo ""
  kubectl get nodes -o wide
  echo ""
  log "Rebuild complete! Cluster is ready. 🎉"
  echo ""
}

# ── Dispatch ─────────────────────────────────────────────────
case "$1" in
  stop)    stop_cluster ;;
  start)   start_cluster ;;
  status)  cluster_status ;;
  rebuild) rebuild_cluster ;;
esac
