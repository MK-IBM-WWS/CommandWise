#!/usr/bin/env bash
set -euo pipefail
if (( EUID != 0 )); then exec sudo -- bash "$0" "$@"; fi
user=commandwise-lab
home=/var/lib/commandwise-lab
lib=/usr/local/lib/commandwise-lab
if ! getent passwd "$user" >/dev/null; then exit 0; fi
[[ "$(getent passwd "$user" | cut -d: -f6)" == "$home" ]] || { echo 'Неверный каталог пользователя лаборатории.' >&2; exit 1; }
uid="$(id -u "$user")"
runtime="/run/user/$uid"
if systemctl cat commandwise-lab.service >/dev/null 2>&1; then
    systemctl disable --now commandwise-lab.service
fi
if [[ -S "$runtime/docker.sock" ]]; then
    lab_docker() { runuser -u "$user" -- env XDG_RUNTIME_DIR="$runtime" docker --host "unix://$runtime/docker.sock" "$@"; }
    ids="$(lab_docker ps -aq --filter label=org.commandwise.lab=true)"
    if [[ -n "$ids" ]]; then
        while read -r container; do
            [[ "$container" =~ ^[a-f0-9]{12,64}$ ]] || exit 1
            lab_docker rm -f "$container"
        done <<< "$ids"
    fi
fi
loginctl disable-linger "$user"
systemctl stop "user@$uid.service"
if systemctl cat commandwise-lab-firewall.service >/dev/null 2>&1; then
    systemctl disable --now commandwise-lab-firewall.service
fi
if [[ -x "$lib/firewall" ]]; then "$lib/firewall" remove; fi
if [[ ${1:-} == --purge ]]; then
    rm -f -- "/etc/systemd/system/user@$uid.service.d/commandwise-lab.conf" \
        "/etc/systemd/system/user-$uid.slice.d/commandwise-lab.conf" \
        /etc/systemd/system/commandwise-lab.service /etc/systemd/system/commandwise-lab-firewall.service
    systemctl daemon-reload
    userdel --remove "$user"
    groupdel commandwise-lab-api 2>/dev/null || true
    rm -rf -- "$lib" /run/commandwise-lab-api
    for distro in debian fedora arch; do
        docker --host unix:///var/run/docker.sock image rm "commandwise-lab-$distro:1" >/dev/null 2>&1 || true
    done
fi
