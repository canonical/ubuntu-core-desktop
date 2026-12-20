#!/bin/bash
set -euo pipefail
REPO="${PROVD_SOURCE_REPO:-https://github.com/example/ubuntu-desktop-provision}"
REF="${PROVD_SOURCE_REF:-core26-provd}"
COMMIT="${PROVD_SOURCE_COMMIT:-}"
