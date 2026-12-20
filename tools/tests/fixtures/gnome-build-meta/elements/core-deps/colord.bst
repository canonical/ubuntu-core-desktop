kind: meson

sources:
- kind: git_repo
  url: github:hughsie/colord.git
  ref: 1.4.8-0-g6666666666666666666666666666666666666666

variables:
  meson-local: >-
    -Dargyllcms_sensor=false
