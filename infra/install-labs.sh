#!/usr/bin/env bash
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
if (( EUID != 0 )); then exec sudo -- bash "$0" "$@"; fi
user=commandwise-lab
group=commandwise-lab-api
home=/var/lib/commandwise-lab
lib=/usr/local/lib/commandwise-lab
docker_host() { docker --host unix:///var/run/docker.sock "$@"; }
die() { echo "$*" >&2; exit 1; }
[[ -s .commandwise/compose.env ]] || die 'Сначала запустите основной установщик.'
[[ "$(stat -fc %T /sys/fs/cgroup)" == cgroup2fs ]] || die 'Linux-лаборатории требуется cgroup v2.'
apt-get update
apt-get install -y --no-remove uidmap dbus-user-session nftables fuse-overlayfs
if [[ -r /etc/astra_version ]] && apt-cache show rootless-helper-astra >/dev/null 2>&1; then
    apt-get install -y --no-remove rootless-helper-astra
elif dpkg-query -W -f='${db:Status-Status}' docker-ce 2>/dev/null | grep -qx installed; then
    apt-get install -y --no-remove docker-ce-rootless-extras
fi
if ! command -v rootlesskit >/dev/null; then
    apt-get install -y --no-remove rootlesskit
fi
launcher="$(command -v dockerd-rootless.sh || true)"
if [[ -z "$launcher" ]]; then
    for candidate in /usr/share/docker.io/contrib/dockerd-rootless.sh /usr/share/docker.io/dockerd-rootless.sh; do
        if [[ -x "$candidate" ]]; then launcher="$candidate"; break; fi
    done
fi
install -d -m 0755 "$lib"
if [[ -z "$launcher" ]]; then
    install -m 0755 infra/rootless-launch.sh "$lib/rootless-launch"
    launcher="$lib/rootless-launch"
fi
if ! getent passwd "$user" >/dev/null; then
    useradd --user-group --create-home --home-dir "$home" --shell /usr/sbin/nologin "$user"
    passwd -l "$user" >/dev/null
fi
[[ "$(getent passwd "$user" | cut -d: -f6)" == "$home" ]] || die 'Уже существует иной аккаунт commandwise-lab.'
uid="$(id -u "$user")"
[[ "$uid" != 0 ]] || die 'Некорректный UID лаборатории.'
[[ "$(id -gn "$user")" == "$user" && "$(id -nG "$user")" == "$user" ]] ||
    die 'Аккаунт лаборатории должен иметь только собственную непривилегированную группу.'
[[ "$(getent passwd "$user" | cut -d: -f7)" == /usr/sbin/nologin ]] ||
    die 'Аккаунт лаборатории должен использовать nologin.'
passwd -l "$user" >/dev/null
getent group "$group" >/dev/null || groupadd --system "$group"
gid="$(getent group "$group" | cut -d: -f3)"
[[ -z "$(getent group "$group" | cut -d: -f4)" ]] || die 'Группа сокета лаборатории должна быть пустой.'
grep -Eq "^($user|$uid):[0-9]+:[0-9]+$" /etc/subuid || die 'Не назначены subuid.'
grep -Eq "^($user|$uid):[0-9]+:[0-9]+$" /etc/subgid || die 'Не назначены subgid.'
[[ -d "$home" && ! -L "$home" && "$(stat -c %u "$home")" == "$uid" ]] || die 'Неверный домашний каталог лаборатории.'
as_lab_home() { runuser -u "$user" -- "$@"; }
as_lab_home chmod 0700 "$home"
# Stop the old runner before any daemon, package or image changes.
if systemctl cat commandwise-lab.service >/dev/null 2>&1; then
    systemctl stop commandwise-lab.service
fi
install -m 0755 infra/lab-firewall.sh "$lib/firewall"
cat > /etc/systemd/system/commandwise-lab-firewall.service <<UNIT
[Unit]
Description=CommandWise Linux lab egress isolation
After=nftables.service
Before=commandwise-lab.service user@$uid.service
[Service]
Type=oneshot
ExecStart=$lib/firewall
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
# Delegate resources only to this dedicated user's systemd manager.
install -d -m 0755 "/etc/systemd/system/user@$uid.service.d"
cat > "/etc/systemd/system/user@$uid.service.d/commandwise-lab.conf" <<UNIT
[Unit]
Requires=commandwise-lab-firewall.service
After=commandwise-lab-firewall.service
[Service]
Delegate=cpu cpuset io memory pids
UNIT
# Bound the entire dedicated user slice, including runtime helpers.
install -d -m 0755 "/etc/systemd/system/user-$uid.slice.d"
cat > "/etc/systemd/system/user-$uid.slice.d/commandwise-lab.conf" <<UNIT
[Slice]
MemoryMax=8G
CPUQuota=700%
TasksMax=1200
UNIT
systemctl daemon-reload
systemctl enable commandwise-lab-firewall.service
systemctl restart commandwise-lab-firewall.service
loginctl enable-linger "$user"
systemctl restart "user@$uid.service"
runtime="/run/user/$uid"
as_lab() { runuser -u "$user" -- env XDG_RUNTIME_DIR="$runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" "$@"; }
lab_docker() { as_lab docker --host "unix://$runtime/docker.sock" "$@"; }
as_lab install -d -m 0700 "$home/.config/systemd/user"
# The private daemon has no network namespace uplink and no bridge.
cat > "$lib/daemon.json" <<JSON
{"bridge":"none","iptables":false,"ip6tables":false,"ip-forward":false,"ip-masq":false,"log-driver":"none","exec-opts":["native.cgroupdriver=systemd"]}
JSON
cat > "$lib/commandwise-lab-docker.service" <<UNIT
[Unit]
Description=CommandWise private rootless Docker
[Service]
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=none
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=none
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_DISABLE_HOST_LOOPBACK=true
ExecStart=$launcher --config-file=$lib/daemon.json --host=unix://$runtime/docker.sock --data-root=$home/docker
Restart=on-failure
RestartSec=3
Delegate=yes
[Install]
WantedBy=default.target
UNIT
chmod 0644 "$lib/daemon.json" "$lib/commandwise-lab-docker.service"
as_lab install -m 0600 "$lib/commandwise-lab-docker.service" "$home/.config/systemd/user/commandwise-lab-docker.service"
as_lab systemctl --user daemon-reload
as_lab systemctl --user enable commandwise-lab-docker.service
as_lab systemctl --user restart commandwise-lab-docker.service
for ((i=0;i<30;i++)); do
    if lab_docker info >/dev/null 2>&1; then break; fi
    sleep 2
done
if ! lab_docker info --format '{{json .SecurityOptions}}' | grep -q 'name=rootless'; then
    as_lab journalctl --user -u commandwise-lab-docker.service --no-pager -n 60 >&2 || true
    die 'Не запустился rootless Docker. Проверьте поддержку пользовательских пространств имён ядром Astra/Debian.'
fi
[[ "$(lab_docker info --format '{{.CgroupVersion}} {{.CgroupDriver}} {{.MemoryLimit}} {{.SwapLimit}} {{.PidsLimit}} {{.CPUCfsQuota}}')" == "2 systemd true true true true" ]] || die 'Rootless Docker не поддерживает необходимые cgroup-ограничения. Не запускаем небезопасную лабораторию.'
# Build using the normal installation engine, then import into the networkless daemon.
for distro in debian fedora arch; do
    image="commandwise-lab-$distro:1"
    docker_host build --pull --tag "$image" --file "labs/Dockerfile.$distro" labs
    docker_host image save "$image" | lab_docker image load
done
# Extract the compiled host runner from the trusted backend image.
image="$(docker_host image inspect commandwise-backend --format '{{.Id}}')"
temp="$(docker_host create "$image")"
trap 'docker_host rm -f "$temp" >/dev/null 2>&1 || true' EXIT
docker_host cp "$temp:/usr/local/bin/commandwise-lab-runner" "$lib/runner.new"
install -m 0755 "$lib/runner.new" "$lib/runner"
rm -f "$lib/runner.new"
nft list table inet cw_lab_guard >/dev/null
as_lab "$lib/runner" --self-test
cat > /etc/systemd/system/commandwise-lab.service <<UNIT
[Unit]
Description=CommandWise Linux laboratory runner
Requires=commandwise-lab-firewall.service user@$uid.service
After=commandwise-lab-firewall.service user@$uid.service
[Service]
User=$user
Group=$group
RuntimeDirectory=commandwise-lab-api
RuntimeDirectoryMode=0750
RuntimeDirectoryPreserve=yes
UMask=0007
ExecStart=$lib/runner
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=read-only
RestrictAddressFamilies=AF_UNIX
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now commandwise-lab.service
systemctl restart commandwise-lab.service
for ((i=0;i<15;i++)); do
    if curl --silent --fail --unix-socket /run/commandwise-lab-api/runner.sock http://lab/health >/dev/null; then break; fi
    sleep 2
done
curl --silent --fail --unix-socket /run/commandwise-lab-api/runner.sock http://lab/health >/dev/null || die 'Лаборатория не готова. journalctl -u commandwise-lab.service -n 100'
sed -i '/^CW_LAB_GID=/d' .commandwise/compose.env
printf 'CW_LAB_GID=%s\n' "$gid" >> .commandwise/compose.env
./commandwise.sh run --rm --no-deps -T backend lab-check
echo 'Три изолированных Linux-образа подготовлены.'
