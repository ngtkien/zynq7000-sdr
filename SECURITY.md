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

## Lab build hosts

Builds on shared machines such as `kien-172` use open-source tools only:
Buildroot, U-Boot, and the Linux kernel from their public git trees.

Do not run Vivado, Vitis, PetaLinux, `xsct`, or `bootgen` on those hosts.
Do not read a license file or point a tool at a license server.

The SD-image script is `docs/scripts/build-zedboard-sd-image.sh`.

## Before every commit

Run `.cursor/skills/publish-safety/scripts/scan-staged.sh` after `git add`
and before `git commit`. A non-zero exit means the index still contains a
secret or a path this policy excludes. Unstage it. Do not push past that
failure.
