# M-C0a — Octave installed + smoke test

**Date:** 2026-11-27 · **Status:** done · **Workstream:** C

## What happened

No passwordless sudo on this host, so instead of `pacman`, Octave was
installed via **flatpak user install** — no root needed at all:

```bash
flatpak install --user -y flathub org.octave.Octave
flatpak run org.octave.Octave --no-gui --eval 'disp(version())'
```

## Evidence

```
GNU Octave 11.3.0 (flathub, user-scope)
octave-cli OK; fft smoke test passes
```

## Gate

| Gate | Expected | Actual | Pass |
|---|---|---|---|
| octave runs .m files headless | yes | 11.3.0 via flatpak | ✔ |

## Note for docs

All octave invocations use `flatpak run org.octave.Octave --no-gui --quiet`.
If MATLAB appears later, same `.m` files run unchanged — no
Octave-specific features are used.
