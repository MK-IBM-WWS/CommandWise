#!/usr/bin/env bash
set -euo pipefail
# Native commands from the shipped corpus and the interactive editors.
common=( cat chmod cp curl df dig du ethtool find grep head host hostnamectl ip kill ls mkdir mtr mv nano nc nmcli nslookup ping ps pwd resolvectl rfkill rm sort ss ssh tail tar tcpdump touch tracepath traceroute uniq vi wc wget )
case "${1:-}" in
    debian) native=( apt apt-cache apt-file dpkg dpkg-query flatpak systemctl ) ;;
    fedora) native=( dnf flatpak rpm systemctl ) ;;
    arch) native=( flatpak makepkg pacman pactree systemctl ) ;;
    *) exit 2 ;;
esac
for command in "${common[@]}" "${native[@]}"; do
    command -v "$command" >/dev/null || { echo "Missing command: $command" >&2; exit 1; }
done
