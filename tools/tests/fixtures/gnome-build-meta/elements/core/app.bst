kind: meson

sources:
- kind: tar
  url: gnome_downloads:app/51/app-51.2.tar.xz
  ref: dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
- kind: git_repo
  url: gnome:gvc.git
  directory: subprojects/gvc
  ref: eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
- kind: git_module
  url: gnome:gvdb.git
  path: subprojects/gvdb
  ref: ffffffffffffffffffffffffffffffffffffffff

build-depends:
- (@): include/gcc-for-recc.yml
- buildsystems/meson.bst
- sdk/demo.bst

depends:
- core-deps/lib.bst
- sdk/helper.bst
- freedesktop-sdk.bst:components/accountsservice.bst

variables:
  meson-local: >-
    -Dapp=true
