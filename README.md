# Term

A terminal emulator for iOS in the manner of Android's [Termux](https://termux.dev): a full-screen terminal, two rows
of extra keys above the keyboard, several sessions in a drawer from the left edge. Made for
[hakios-alioth](https://github.com/xiongnemo/hakios-alioth), iOS 16.5 on a Redmi K40, where an application may start
programs and the package manager's prefix (`/var/jb`, Procursus: bash, apt) is there.

- **The screen**: [libvterm](https://www.leonerd.org.uk/code/libvterm/) 0.3.3 (MIT, in `vterm/`) keeps it --
  xterm-256color, true colour, the alternate screen (vim, less, htop), wide characters; drawn with Core Text in the
  monospaced system font, Termux's colours.
- **The shell**: a pseudo-terminal running the user's login shell: `/var/jb/usr/bin/hakios-shell` (hakios-alioth's
  wrapper: bash with a locale this iOS has), else the prefix's bash, else `/bin/sh`. When it ends, Return starts it
  again.
- **Extra keys** (Termux's default rows): `ESC / - HOME ↑ END PGUP` and `TAB CTRL ALT ← ↓ → PGDN`. CTRL and ALT stay
  down for the next key (Ctrl+C, Ctrl+D, Ctrl+Z...).
- **Sessions**: swipe in from the left edge for the drawer; "New session", tap one to switch, swipe one left to
  close it.
- **Touch**: tap to show or hide the keyboard; pinch to size the text (kept); drag up and down through what scrolled
  off the top; long-press for Paste and Copy (the visible text).
- A hardware keyboard: arrows, Escape, Tab, Home/End, Page Up/Down, Ctrl and Alt combinations.

## Build

On a computer with a clang that targets iOS and an iPhoneOS SDK (no Swift, no Xcode project):

```
CC=xnu-clang SDK=$THEOS/sdks/iPhoneOS16.5.sdk ./build.sh      # elsewhere
./build.sh                                                   # macOS with Xcode
```

`build/Term.ipa`, signed ad hoc when `ldid` is there. It is not signed by Apple: it installs on an iOS that takes
such apps (hakios-alioth's installer, TrollStore, a jailbreak's), or after re-signing.

## Licence

MIT (`LICENSE`); libvterm is MIT too (`vterm/LICENSE`).
