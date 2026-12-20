kind: meson

sources:
- kind: tar
  url: gnome_downloads:gvfs/1.62/gvfs-1.62.0.tar.xz
  ref: 9999999999999999999999999999999999999999999999999999999999999999

variables:
  meson-local: >-
    -Dgoogle=false
