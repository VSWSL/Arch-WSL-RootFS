#!/usr/bin/env bash
# Tests a built rootfs as far as Linux allows: contents, first boot, user
# setup, pacman, languages and the links for graphical apps.
# Usage: test/smoke.sh rootfs.tar.gz
# Needs Docker and root in the container (--privileged). Windows, WSLg and the
# launcher app are not covered.
set -euo pipefail

archive=$1
image=wsl-rootfs-test
box=wsl-rootfs-test
failures=0

check() { # check "description" command...
    local description=$1 output
    shift
    if output=$("$@" 2>&1); then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        sed 's/^/      /' <<< "$output" | tail -n 25
        failures=$((failures + 1))
    fi
}
in_box() { docker exec "$box" bash -c "$1"; }
cleanup() { docker rm -f "$box" > /dev/null 2>&1 || true; }
trap cleanup EXIT

listing=$(tar -tzf "$archive" | sed 's#^\./##')
in_archive() { grep -qxF -- "$1" <<< "$listing"; }
not_in_archive() { ! grep -E -- "$1" <<< "$listing"; }

# What the archive holds.
check "the root of the filesystem is at the top of the archive" in_archive etc/passwd
check "WSL settings are included" in_archive etc/wsl.conf
check "no leftover Docker marker" not_in_archive '^\.dockerenv$'
check "no build files" not_in_archive '^(Dockerfile|test/|README|LICENSE)'
check "no package cache" not_in_archive '^var/cache/pacman/pkg/.'

cleanup
docker import "$archive" "$image" > /dev/null

# The commands that the launcher runs on first start, see DistributionInfo.cpp.
create_user='
    set -e
    /usr/sbin/useradd -m tester
    /usr/sbin/usermod -aG wheel tester
    printf "%s\n%s\n" Tr0ub4dor-and-3 Tr0ub4dor-and-3 | /usr/bin/passwd tester
    test "$(/usr/bin/id -u tester)" = 1000'

boot_systemd() {
    cleanup
    docker run -d --name "$box" --privileged --cgroupns=private --tmpfs /run "$image" bash -c '
        mkdir -p /mnt/wslg/.X11-unix /mnt/wslg/runtime-dir/pulse
        touch /mnt/wslg/runtime-dir/wayland-0 /mnt/wslg/runtime-dir/wayland-0.lock
        exec /sbin/init' > /dev/null
    # Wait for the boot to settle. "degraded" is judged by the checks below.
    timeout 120 docker exec "$box" bash -c \
        'until systemctl is-system-running 2> /dev/null | grep -qE "running|degraded"; do sleep 1; done' || true
}
systemd_checks() {
    check "systemd finishes booting" in_box 'systemctl is-system-running | grep -E "running|degraded"'
    echo "      failed units: $(in_box 'systemctl list-units --failed --plain --no-legend' | awk '{print $1}' | xargs)"
    for unit in systemd-networkd NetworkManager systemd-resolved; do
        check "$unit stays off" in_box "! systemctl is-active $unit.service"
    done
    check "/tmp is not replaced at boot" in_box '! mountpoint -q /tmp'
    check "WSLg's X11 socket is linked into /tmp" \
        in_box 'test "$(readlink /tmp/.X11-unix)" = /mnt/wslg/.X11-unix'
}
session_checks() {
    check "a login session starts for the new user" in_box '
        loginctl enable-linger tester
        for _ in $(seq 30); do test -L /run/user/1000/wayland-0 && break; sleep 1; done
        systemctl is-active user@1000.service'
    check "WSLg's Wayland and sound sockets are linked for the user" in_box '
        test "$(readlink /run/user/1000/wayland-0)" = /mnt/wslg/runtime-dir/wayland-0 &&
        test "$(readlink /run/user/1000/pulse)" = /mnt/wslg/runtime-dir/pulse'
}
finish() {
    echo
    if ((failures)); then
        echo "$failures check(s) failed"
        exit 1
    fi
    echo "All checks passed"
}

check "no private pacman key" not_in_archive '^etc/pacman\.d/gnupg/(private-keys-v1\.d|openpgp-revocs\.d)/.'

boot_systemd
systemd_checks
check "no units failed" in_box '! systemctl list-units --failed --plain --no-legend | grep .'
check "the installation got its own machine ID" in_box 'grep -qE "^[0-9a-f]{32}$" /etc/machine-id'

check "the launcher can create the user" in_box "$create_user"
check "the user can use sudo" in_box \
    'echo Tr0ub4dor-and-3 | su tester -c "sudo -S -k id -u" 2> /dev/null | grep -x 0'
session_checks

check "the installation made its own pacman key" in_box '
    for _ in $(seq 60); do systemctl is-active -q pacman-init && break; sleep 1; done
    systemctl is-active pacman-init && ls /etc/pacman.d/gnupg/private-keys-v1.d/*.key'
check "the removed community repository is not configured" in_box '! grep -E "^\[(community|testing)\]" /etc/pacman.conf'
check "pacman can update" in_box 'pacman -Syu --noconfirm'
check "pacman can install a signed package" in_box 'pacman -S --noconfirm tree && tree --version'

check "Chinese and other languages can be generated" in_box '
    sed -i "s/^#\(zh_CN.UTF-8\|de_DE.UTF-8\)/\1/" /etc/locale.gen && locale-gen &&
    locale -a | grep -i zh_CN.utf8 && locale -a | grep -i de_DE.utf8'
check "command output is translated" in_box 'LC_ALL=zh_CN.UTF-8 ls /missing 2>&1 | grep 没有'
check "packages have their translations and man pages" in_box \
    '! pacman -Qkq | grep -v "^filesystem " | grep -E " /usr/share/"'
finish
