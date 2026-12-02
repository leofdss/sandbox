#!/usr/bin/env bash
# VM de teste do workflow "runtime": uma distribuição Linux inteira (kernel
# próprio, systemd, SELinux ou AppArmor) dentro do runner, com QEMU e KVM, a
# partir da imagem de nuvem oficial da distribuição.
#
#   runtime-vm.sh start IMAGEM.qcow2   cria o disco, liga a VM e espera o SSH
#   runtime-vm.sh ssh COMANDO          executa na VM, como o usuário "tester"
#   runtime-vm.sh reboot               reinicia a VM e espera o SSH
#
# O usuário "tester" é comum (UID 1000, com sudo), criado pelo cloud-init. A
# chave SSH é gerada na hora e a porta 22 da VM só é publicada no loopback do
# runner (VM_SSH_PORT, padrão 2222).
set -euo pipefail

VM_DIR="${VM_DIR:-${RUNNER_TEMP:-/tmp}/vm}"
PORT="${VM_SSH_PORT:-2222}"
KEY="${VM_DIR}/id_ed25519"

vm_ssh() {
    ssh -i "${KEY}" -p "${PORT}" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=20 \
        tester@127.0.0.1 "$@"
}

wait_ssh() {
    for _ in $(seq 1 90); do
        if vm_ssh true </dev/null 2>/dev/null; then
            return 0
        fi
        sleep 5
    done
    echo 'a VM não respondeu por SSH; fim do console:' >&2
    tail -n 60 "${VM_DIR}/console.log" >&2 || true
    return 1
}

case "${1:-}" in
    start)
        image="$(realpath -- "$2")"
        mkdir -p "${VM_DIR}"
        ssh-keygen -q -t ed25519 -N '' -C runtime-vm -f "${KEY}"
        qemu-img create -q -f qcow2 -F qcow2 -b "${image}" "${VM_DIR}/disk.qcow2" 40G
        printf 'instance-id: runtime-vm\nlocal-hostname: runtime-vm\n' > "${VM_DIR}/meta-data"
        cat > "${VM_DIR}/user-data" <<EOF
#cloud-config
users:
  - name: tester
    gecos: Tester
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: true
    ssh_authorized_keys:
      - $(sed -n 1p "${KEY}.pub")
ssh_pwauth: false
EOF
        xorriso -as mkisofs -quiet -output "${VM_DIR}/seed.iso" -volid cidata -joliet -rock \
            "${VM_DIR}/user-data" "${VM_DIR}/meta-data"
        qemu-system-x86_64 \
            -enable-kvm -cpu host -smp "${VM_CPUS:-4}" -m "${VM_MEMORY:-8192}" \
            -drive "file=${VM_DIR}/disk.qcow2,if=virtio,cache=unsafe,discard=unmap" \
            -drive "file=${VM_DIR}/seed.iso,if=virtio,format=raw,readonly=on" \
            -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" \
            -device virtio-net-pci,netdev=n0,romfile= \
            -device virtio-rng-pci \
            -display none -monitor none \
            -serial "file:${VM_DIR}/console.log" \
            -daemonize -pidfile "${VM_DIR}/qemu.pid"
        wait_ssh
        # O cloud-init ainda pode estar terminando quando o SSH responde. O
        # linger mantém a sessão do usuário entre uma chamada de SSH e outra,
        # como numa máquina em que ele continua logado.
        vm_ssh 'cloud-init status --wait >/dev/null 2>&1 || true; sudo loginctl enable-linger tester' </dev/null
        ;;
    ssh)
        shift
        vm_ssh "$@"
        ;;
    reboot)
        vm_ssh 'sudo systemctl reboot' </dev/null || true
        sleep 20
        wait_ssh
        ;;
    *)
        printf 'uso: %s start IMAGEM.qcow2 | ssh COMANDO | reboot\n' "$0" >&2
        exit 2
        ;;
esac
