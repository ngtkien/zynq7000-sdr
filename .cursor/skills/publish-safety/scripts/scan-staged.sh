#!/bin/bash
# Exit non-zero when the index contains a path or a secret this repo must not publish.
set -eu

root=$(git rev-parse --show-toplevel)
cd "$root"

if git diff --cached --quiet; then
  echo "scan-staged: nothing staged"
  exit 0
fi

fail=0
while IFS= read -r path; do
  case "$path" in
    repos/*|docs/pdf/*|docs/wiki/*)
      echo "scan-staged: excluded path staged: $path"
      fail=1
      ;;
    *.xsa|*.bit|*.hdf|*.ltx|*.lic|*.pem|*.key)
      echo "scan-staged: binary or secret file staged: $path"
      fail=1
      ;;
  esac
done < <(git diff --cached --name-only)

# Assignment or header forms only, so this script can name the patterns it rejects.
if git diff --cached -U0 | grep -E -n \
  -e 'BEGIN (OPENSSH |RSA |EC )?PRIVATE KEY' \
  -e 'XILINXD_LICENSE_FILE=[A-Za-z0-9/].+' \
  -e 'LM_LICENSE_FILE=[A-Za-z0-9/].+' \
  -e 'AKIA[0-9A-Z]{16}' \
  -e 'ghp_[A-Za-z0-9]{20,}' \
  -e 'github_pat_[A-Za-z0-9_]{20,}' \
  -e 'xox[baprs]-[A-Za-z0-9-]{10,}'
then
  echo "scan-staged: secret pattern in the staged diff"
  fail=1
fi

if [[ "$fail" -ne 0 ]]; then
  echo "scan-staged: failed. See SECURITY.md"
  exit 1
fi

echo "scan-staged: ok"
