kind: meson

(@): elements/sdk/demo.inc

depends:
  (>):
  - core-deps/lib.bst

variables:
  demo_flag: "enabled"
  (?):
  - channel != "nightly":
      demo_flag: "disabled"
  meson-local: >-
    -Ddemo=%{demo_flag}
    -Dbranch=%{branch}
