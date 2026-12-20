kind: meson

sources:
- kind: git_repo
  url: gnome:helper.git
  ref: v2.3.4-0-gbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

variables:
  meson-local: >-
    -Dhelper=true
