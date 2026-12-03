---
name: flash-sd
description: Write a Stephania release (default the latest) to the microSD card in this Mac, so it can be put into the Raspberry Pi. Use whenever the owner asks to put a release or version on the SD card, flash or burn it, or to install a version on the Pi by card.
---

Run `.claude/skills/flash-sd/flash.sh [version] [diskN]` and report what it printed.

- No sudo and no password: the card is formatted FAT32 and the release ZIP
  (RAM installer) is extracted onto it; the Pi writes the A/B layout itself
  at the first boot (docs/INSTALL.md). Never use `dd` to `/dev/rdisk*`.
- The script downloads only the ZIP and SHA256SUMS, checks the signature
  against `os/release/keys/release-signing.pub` and the ZIP hash, picks the
  only external removable disk (or the one given), and refuses anything
  else. It erases that card.
- The release must be published (assets uploaded). If the release workflow
  is still running, wait for it first.
- After the Pi boots from the card, the installer runs for about a minute;
  then set it up with Stephania Connect.
