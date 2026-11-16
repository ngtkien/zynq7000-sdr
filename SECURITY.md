# Publish policy

This tree is a local notebook for the ZedBoard (Zynq-7020) + FMCOMMS3 work.
It may be pushed to a git host later. The commit that lands on that host must
stay free of lab secrets and of other people's source trees.

## What this git repo tracks

- `INDEX.md`, the guides under `docs/*.md`, and `docs/scripts/`
- `repos.manifest.json`, the pin file for the upstream checkouts
- `.cursor/rules/` and `.cursor/skills/`
- This policy

## What stays untracked

- `repos/` — upstream clones (openwifi, Analog Devices, and the rest). They
  keep their own remotes.
- `docs/pdf/` and `docs/wiki/` — vendor manuals and wiki snapshots.
- Bitstreams, XSA/HDF handoff files, and SD-card images.
- License files, license-server addresses, SSH private keys, tokens, and
  `.env` files.

## Image builds

The supported ZedBoard images are:

- `docs/scripts/build-kuiper.sh` — ADI Kuiper card for `zed_fmcs2` (needs Vitis 2022.2)
- `docs/scripts/build-petalinux.sh` — PetaLinux 2022.2 console image (needs PetaLinux and Vivado 2022.2)

Do not start a Buildroot image build for this board. Tool paths and the
build host live in `build-machine.env` (see `build-machine.env.example`).
Logs name that host `<build-machine>`. Do not copy a license file or a
license-server address into the repo.

## Before every commit

Run `.cursor/skills/publish-safety/scripts/scan-staged.sh` after `git add`
and before `git commit`. A non-zero exit means the index still contains a
secret or a path this policy excludes. Unstage it. Do not push past that
failure.
