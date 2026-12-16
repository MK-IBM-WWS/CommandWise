#!/usr/bin/env bash
# For distributions which ship RootlessKit and dockerd but omit dockerd-rootless.sh.
set -euo pipefail
(( EUID != 0 )) || exit 1
: "${XDG_RUNTIME_DIR:?}"
exec rootlesskit --net=none --port-driver=none --copy-up=/etc --copy-up=/run \
    --propagation=rslave --state-dir="$XDG_RUNTIME_DIR/commandwise-rootless" \
    /bin/bash -c '
        set -eu
        test "$(id -u)" = 0
        test "$(stat -fc %T /run)" = tmpfs
        # These paths are child namespace symlinks created by RootlessKit.
        for path in /run/docker /run/containerd /run/xtables.lock; do
            if test -L "$path"; then rm -- "$path"; fi
        done
        exec dockerd --rootless "$@"
    ' commandwise-rootless "$@"
