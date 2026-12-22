#!/usr/bin/env bash
# Tests a built rootfs as far as Linux allows: contents, first boot, user
# setup, pacman and languages.
# Usage: test/smoke.sh rootfs.tar.gz
# Needs Docker and root in the container (--privileged). test/windows.ps1 covers
# what only real WSL can show.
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
        # WSL mounts the X11 socket of WSLg like this before it starts systemd.
        mkdir -p /mnt/wslg/.X11-unix /tmp/.X11-unix
        touch /mnt/wslg/.X11-unix/X0
        mount --bind -o ro /mnt/wslg/.X11-unix /tmp/.X11-unix
        # A privileged container shares the console of the machine it runs on, so
        # setting that up can fail there. test/windows.ps1 covers this unit.
        mkdir -p /run/systemd/system
        ln -s /dev/null /run/systemd/system/systemd-vconsole-setup.service
        exec /sbin/init' > /dev/null
    # Wait for the boot to settle. "degraded" is judged by the checks below.
    timeout 120 docker exec "$box" bash -c \
        'until systemctl is-system-running 2> /dev/null | grep -qE "running|degraded"; do sleep 1; done' || true
}
systemd_checks() {
    check "systemd finishes booting" in_box 'systemctl is-system-running | grep -E "running|degraded"'
    for unit in systemd-networkd NetworkManager systemd-resolved; do
        check "$unit stays off" in_box "! systemctl is-active $unit.service"
    done
    check "/tmp is not replaced at boot" in_box '! mountpoint -q /tmp'
    check "the X11 socket for graphical apps survives the boot" in_box 'test -e /tmp/.X11-unix/X0'
    check "no units failed" in_box '! systemctl list-units --failed --plain --no-legend | grep .'
}
session_checks() {
    check "a login session starts for the new user" in_box '
        loginctl enable-linger tester
        for _ in $(seq 30); do systemctl is-active -q user@1000.service && break; sleep 1; done
        systemctl is-active user@1000.service'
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
check "no machine ID is shipped" docker run --rm "$image" \
    bash -c 'test -e /etc/machine-id && ! test -s /etc/machine-id'

boot_systemd
systemd_checks
check "the installation got its own machine ID" in_box 'grep -qE "^[0-9a-f]{32}$" /etc/machine-id'

check "the launcher can create the user" in_box "$create_user"
check "the user can use sudo" in_box \
    'echo Tr0ub4dor-and-3 | su tester -c "sudo -S -k id -u" 2> /dev/null | grep -x 0'
session_checks

check "the installation made its own pacman key" in_box '
    for _ in $(seq 60); do systemctl is-active -q pacman-init || break; sleep 1; done
    systemctl show -p Result pacman-init | grep -x Result=success && ls /etc/pacman.d/gnupg/private-keys-v1.d/*.key'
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
