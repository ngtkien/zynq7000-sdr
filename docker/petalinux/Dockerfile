# Ubuntu 22.04 host for PetaLinux 2022.2 (matches the zed_fmcs2 XSA version).
# PetaLinux is installed at runtime by docker/petalinux/setup.sh — the AMD
# installer requires a license acceptance and cannot be redistributed, so it
# is intentionally NOT baked into this image.
FROM ubuntu:22.04

ARG USER_UID=1000
ARG USER_GID=1000

ENV DEBIAN_FRONTEND=noninteractive

# UG1144 (2022.2) host package list + sshd/rsync for the --remote workflow.
RUN dpkg --add-architecture i386 && apt-get update && apt-get install -y --no-install-recommends \
    gawk wget git diffstat unzip texinfo gcc-multilib build-essential \
    chrpath socat cpio python3 python3-pip python3-pexpect xz-utils \
    debianutils iputils-ping python3-git python3-jinja2 libegl1-mesa \
    libsdl1.2-dev xterm mesa-common-dev zstd libgnutls28-dev libtinfo5 \
    bc file bzip2 lz4 sudo locales ca-certificates openssh-server rsync \
    ncurses-dev nano less curl \
    autoconf libtool net-tools libssl-dev flex bison libncurses5 libncurses5-dev \
    libncursesw5-dev zlib1g:i386 libselinux1 screen pax u-boot-tools \
    device-tree-compiler dosfstools mtools \
 && rm -rf /var/lib/apt/lists/* \
 && echo "dash dash/sh boolean false" | debconf-set-selections \
 && ln -sf bash /bin/sh

# PetaLinux bitbake needs a UTF-8 locale.
RUN locale-gen en_US.UTF-8
ENV LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

# PetaLinux refuses to run as root — use a non-root user whose uid/gid match
# the host user so the bind-mounted home has sane ownership.
RUN groupadd -g "$USER_GID" petalinux 2>/dev/null || true \
 && useradd -m -s /bin/bash -u "$USER_UID" -g "$USER_GID" petalinux \
 && echo 'petalinux ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/petalinux

# Host networking is used (no docker bridge), so sshd listens on 2222
# directly to avoid colliding with any host sshd on port 22.
RUN mkdir -p /run/sshd /home/petalinux/.ssh /etc/ssh/sshd_config.d \
 && chmod 700 /home/petalinux/.ssh \
 && chown -R petalinux:petalinux /home/petalinux/.ssh \
 && printf 'Port 2222\nListenAddress 127.0.0.1\nPasswordAuthentication no\n' > /etc/ssh/sshd_config.d/zed-petalinux.conf

EXPOSE 2222
CMD ["/usr/sbin/sshd", "-D", "-e"]
