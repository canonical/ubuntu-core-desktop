kind: meson

sources:
- kind: tar
  url: gnome_downloads:gnome-session/51/gnome-session-51.0.tar.xz
  ref: 1111111111111111111111111111111111111111111111111111111111111111

variables:
  meson-local: >-
    -Dmimeapps=false
