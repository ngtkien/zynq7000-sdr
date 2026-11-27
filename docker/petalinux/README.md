# Docker-based PetaLinux 2022.2 build machine

This directory turns a Docker container into the `<build-machine>` that
`scripts/penta-linux.sh --remote` and `scripts/adi-kuiper-linux.sh --remote`
already know how to drive. No changes to the build scripts are needed: the
container runs `sshd`, gets an ssh alias (`petalinux-docker`), and the scripts
rsync inputs in / pull outputs out exactly as with a physical build host.

Why Docker: PetaLinux 2022.2 only supports x86_64 Ubuntu 20.04/22.04. The host
here is Arch-family, and 2022.2 is required because the `zed_fmcs2` XSA was
exported by Vivado 2022.2 and the newest `meta-adi` branch (AD9361 integration)
is 2023_R2 — nothing newer will work for this board.

## One-time setup

1. **Download the installer manually** (AMD requires a free account login;
   the file cannot be redistributed):

   - Search "PetaLinux 2022.2 installer" on amd.com, or use the Xilinx download
     center. File name looks like `petalinux-v2022.2-final-installer.run`
     (~2 GB).
   - Put it in this repo's `.cache/` directory.

2. Build + install + wire everything:

```bash
docker/petalinux/setup.sh build       # Ubuntu 22.04 image with UG1144 deps (~5 min)
docker/petalinux/setup.sh install     # installs PetaLinux into the container home
docker/petalinux/setup.sh ssh-setup   # ssh key + ~/.ssh/config entry
docker/petalinux/setup.sh env         # updates build-machine.env
docker/petalinux/setup.sh verify      # smoke test
```

Or all in one after the installer is in place: `docker/petalinux/setup.sh all`

3. Build:

```bash
scripts/penta-linux.sh --remote create
scripts/penta-linux.sh --remote config     # first run is interactive — see note below
scripts/penta-linux.sh --remote all
```

## How it fits together

- Container `zed-petalinux` runs `sshd` on `127.0.0.1:2222`, user `petalinux`
  (uid/gid match the host user).
- The container's home `/home/petalinux` is bind-mounted to
  `.cache/petalinux-home/` (untracked, survives container recreation). This is
  where PetaLinux itself, the remote workspace `zedboard-sdr-build/`, and the
  large Yocto/sstate build output live — expect **30+ GB** there.
- PetaLinux bundles `bootgen`, so no Vivado is needed inside the container for
  packaging `BOOT.BIN`.
- `build-machine.env` ends up with `BUILD_MACHINE_SSH=petalinux-docker`,
  `PETALINUX_SETTINGS=/home/petalinux/petalinux-2022.2/settings.sh`.

## Notes and gotchas

- **First `config` is interactive** (menuconfig + root password). Run it in a
  terminal. If `--remote config` fails for lack of a tty, either run
  `ssh -t petalinux-docker` yourself, or use `docker/petalinux/setup.sh shell`,
  source the settings, and run `petalinux-config` in
  `~/zedboard-sdr-build/petalinux-work/zed7020-quick` once by hand.
- The container needs no license: Zynq-7020 needs no Vivado license and
  PetaLinux itself is free.
- Disk: the Yocto build downloads several GB and `sstate` grows large. Prune
  with `docker exec zed-petalinux rm -rf /home/petalinux/zedboard-sdr-build/petalinux-work/zed7020-quick/build/downloads`
  only if you accept re-downloading.
- If the container is deleted (`docker rm zed-petalinux`), PetaLinux survives
  because it lives in the bind-mounted home — but sshd host keys change; run
  `ssh-keygen -R '[127.0.0.1]:2222'` and `ssh-setup` again.
- `stop` / `shell` subcommands exist for maintenance.

## What is intentionally NOT here

- The PetaLinux installer (licensing — download it yourself).
- Vivado. Not needed: the XSA is prebuilt in `repos/open-sdr/openwifi-hw-img`,
  and `bootgen` ships with PetaLinux.
