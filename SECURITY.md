# Publish policy

This tree is a local notebook for the ZedBoard (Zynq-7020) + FMCOMMS3 work.
It may be pushed to a git host later. The commit that lands on that host must
stay free of lab secrets and of other people's source trees.

## What this git repo tracks

- `INDEX.md`, the guides under `docs/*.md`, `projects/*.md`, and `scripts/`
- `repos.manifest.json`, the pin file for the upstream checkouts
- `.cursor/rules/` and `.cursor/skills/`
- This policy

## What stays untracked

- `projects/wifi6-zed-lab/` — HE PHY lab tree (may use separate Git history; gitignored by default).
- `repos/` — upstream clones (openwifi, Analog Devices, and the rest). They
  keep their own remotes.
- `docs/pdf/` and `docs/wiki/` — vendor manuals and wiki snapshots.
- Bitstreams, XSA/HDF handoff files, and SD-card images.
- License files, license-server addresses, SSH private keys, tokens, and
  `.env` files.

## Image builds

The supported ZedBoard images are:

- `scripts/adi-kuiper-linux.sh` — canonical self-built ADI Linux/openwifi boot artifacts for `zed_fmcs2`
- `scripts/adi-kuiper-linux.sh --remote` — Xilinx-dependent BOOT.BIN packaging on `<build-machine>`

Do not start a Buildroot image build for this board. Tool paths and the
build host live in `build-machine.env` (see `build-machine.env.example`).
Logs name that host `<build-machine>`. Do not copy a license file or a
license-server address into the repo.

## Before every commit

Run `.cursor/skills/publish-safety/scripts/scan-staged.sh` after `git add`
and before `git commit`. A non-zero exit means the index still contains a
secret or a path this policy excludes. Unstage it. Do not push past that
failure.
