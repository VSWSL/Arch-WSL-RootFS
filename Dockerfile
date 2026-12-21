FROM archlinux:latest

COPY etc /etc
COPY usr /usr

RUN pacman-key --init && pacman-key --populate archlinux

RUN pacman -Syu --noconfirm

# The base image leaves out translations, locale sources and man pages, and its
# packages keep missing them after pacman.conf is replaced. Install them again
# to get the complete files. "filesystem" owns /etc/hosts and /etc/resolv.conf,
# which Docker keeps read only during a build.
RUN pacman -Qqn | grep -vx filesystem | pacman -S --noconfirm -

RUN pacman -S --needed --noconfirm sudo nano vim git base-devel wget curl

RUN echo "%wheel        ALL=(ALL)       ALL" >> /etc/sudoers

# WSL manages the network, name resolution and /tmp itself, and first boot
# questions would wait for a console that nobody sees.
RUN systemctl mask \
        NetworkManager.service \
        systemd-firstboot.service \
        systemd-networkd.service \
        systemd-networkd.socket \
        systemd-networkd-wait-online.service \
        systemd-resolved.service \
        tmp.mount \
    && systemctl enable pacman-init.service \
    && systemctl --global enable systemd-tmpfiles-setup.service

# Leave out what every installation has to create for itself, and the cache.
# This has to stay the last step.
RUN rm -rf /etc/pacman.d/gnupg/private-keys-v1.d/* \
        /etc/pacman.d/gnupg/openpgp-revocs.d/* \
        /etc/pacman.d/gnupg/S.* \
        /var/cache/pacman/pkg/* \
        /var/log/pacman.log \
    && : > /etc/machine-id
