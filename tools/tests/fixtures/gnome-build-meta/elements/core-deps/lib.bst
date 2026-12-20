kind: meson

sources:
- kind: tar
  url: gnome_downloads:lib/1.0/lib-1.0.tar.xz
  ref: cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
- kind: patch
  path: patches/demo/fix.patch

variables:
  meson-local: >-
    -Dlib=true
