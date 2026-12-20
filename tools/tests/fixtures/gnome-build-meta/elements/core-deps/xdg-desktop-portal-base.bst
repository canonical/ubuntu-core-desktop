kind: meson

sources:
- kind: git_repo
  url: github:flatpak/xdg-desktop-portal.git
  ref: 1.22.1-0-g1234567890123456789012345678901234567890
- kind: git_repo
  url: gnome:libglnx.git
  directory: subprojects/libglnx
  ref: abcdefabcdefabcdefabcdefabcdefabcdefabcd

variables:
  meson-local: >-
    -Dtests=disabled
    -Ddocumentation=disabled
