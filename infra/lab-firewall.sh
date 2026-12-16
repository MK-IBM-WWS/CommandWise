#!/usr/bin/env bash
# Own table only. The dedicated UID and its allocated subordinate UIDs have no host IP egress.
set -euo pipefail
user=commandwise-lab
table=cw_lab_guard
if [[ ${1:-} == remove ]]; then
    if nft list table inet "$table" >/dev/null 2>&1; then nft delete table inet "$table"; fi
    exit 0
fi
uid="$(id -u "$user")"
rules="$(mktemp)"
trap 'rm -f -- "$rules"' EXIT
if nft list table inet "$table" >/dev/null 2>&1; then
    printf 'delete table inet %s\n' "$table" >> "$rules"
fi
printf 'add table inet %s\nadd chain inet %s output { type filter hook output priority -150; policy accept; }\n' "$table" "$table" >> "$rules"
printf 'add rule inet %s output meta skuid %s counter drop\n' "$table" "$uid" >> "$rules"
count=0
while IFS=: read -r owner first length; do
    [[ "$owner" == "$user" || "$owner" == "$uid" ]] || continue
    [[ "$first" =~ ^[0-9]+$ && "$length" =~ ^[0-9]+$ ]] || exit 1
    ((first >= 65536 && length >= 65536)) || exit 1
    last=$((first+length-1))
    printf 'add rule inet %s output meta skuid %s-%s counter drop\n' "$table" "$first" "$last" >> "$rules"
    count=$((count+1))
done < /etc/subuid
((count > 0))
nft -f "$rules"
