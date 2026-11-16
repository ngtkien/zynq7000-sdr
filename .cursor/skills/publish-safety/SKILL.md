---
name: publish-safety
description: >-
  Keep the ZedBoard notebook publishable. Use before git add, commit, or push,
  when writing build scripts, when using a lab or shared build host, or when
  the user mentions secrets, licenses, gitignore, or uploading the repo.
---

# Publish safety

Follow `SECURITY.md`. This skill is the check to run, not a second policy.

## Before a commit

1. Confirm `.gitignore` still excludes `repos/`, `docs/pdf/`, `docs/wiki/`, `*.xsa`, `*.bit`, `*.lic`, and private keys.
2. Stage only paths the policy allows.
3. Run the scanner and stop if it fails:

```bash
.cursor/skills/publish-safety/scripts/scan-staged.sh
```

4. Read the staged diff yourself for hostnames tied to a license server, passwords, and tokens. The scanner does not see every secret shape.

## Image builds

Use `docs/scripts/build-kuiper.sh` for the AD9361/openwifi card and `docs/scripts/build-petalinux.sh` for the PetaLinux console image. Do not start a Buildroot image for this board.

Load paths from `build-machine.env`. In anything that is committed or printed as a log, call the host `<build-machine>`. Do not print or copy a hostname, license file, or license-server address into the repo or a script.

## If the scanner fails

Unstage the path (`git restore --staged`) or delete the secret from the file, then scan again. Do not push, and do not rewrite a published commit to hide a secret that already left the machine. Tell the user which path matched.
