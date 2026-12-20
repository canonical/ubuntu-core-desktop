kind: meson

sources:
- kind: tar
  url: gnome_downloads:at-spi2-core/2.62/at-spi2-core-2.62.2.tar.xz
  ref: 2222222222222222222222222222222222222222222222222222222222222222

variables:
  meson-local: >-
    -Ddocs=true
