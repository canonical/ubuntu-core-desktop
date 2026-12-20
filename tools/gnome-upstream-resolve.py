#!/usr/bin/env python3
"""Resolve GNOME upstream modules for the `build.sh --upstream stable` variant.

The resolver uses the latest stable `GNOME/gnome-build-meta` tag as the
compatibility manifest.  It parses the BuildStream elements under
`elements/core`, `elements/sdk`, `elements/core-deps` and
`elements/sdk-deps`, maps every manifest-pinned GNOME module version to the
exact tag and commit in the GNOME GitLab Tags API, and adds upstream
modules needed by the local GNOME snap recipes that are not present in
those manifest directories.

Lockfile schema (output-dir/gnome-build-meta.lock.json)
-------------------------------------------------------
```
{
  "schema_version": 1,
  "target": "stable",
  "manifest": {
    "project": "GNOME/gnome-build-meta",
    "tag": "51.2",
    "commit": "<40-hex commit>",
    "tarball_url": "https://gitlab.gnome.org/GNOME/gnome-build-meta/-/archive/51.2/gnome-build-meta-51.2.tar.gz"
  },
  "modules": {
    "<module-name>": {
      "name": "<module-name>",
      "origin": "gnome-build-meta" | "freedesktop-sdk" |
                "freedesktop-sdk-extra" | "local-sources",
      "kind": "meson" | "autotools" | "filter" | ... | null,
      "element_path": "elements/core/gnome-shell.bst" | null,
      "source_element": "elements/core-deps/xdg-desktop-portal-base.bst" | null,
      "version": "51.2" | null,
      "repo_url": "https://gitlab.gnome.org/GNOME/gnome-shell.git" | null,
      "tag": "51.2" | null,
      "commit": "<40-hex commit>" | null,
      "ref": "<raw ref or tag>" | null,
      "tar_url": "https://download.gnome.org/sources/..." | null,
      "tar_sha256": "<64-hex sha256>" | null,
      "subprojects": [
        {
          "name": "gvc",
          "directory": "subprojects/gvc",
          "repo_url": "https://gitlab.gnome.org/GNOME/libgnome-volume-control.git",
          "ref": "<sha>",
          "commit": "<sha>"
        }
      ],
      "meson_options": ["-Dextensions-tool:bash_completion=disabled"],
      "patches": ["patches/woff2/gcc15.patch"],
      "depends": ["core-deps/upower.bst", "..."],
      "build_depends": ["buildsystems/meson.bst", "..."],
      "runtime_depends": ["..."],
      "snaps": ["gnome-desktop-runtime", "..."]
    }
  },
  "build_order": ["glib", "...", "gnome-shell"],
  "unresolved": [
    {"snap": "pipewire-snap", "module": "pipewire", "reason": "..."}
  ]
}
```

Field notes:

* `patches` are paths relative to the output directory.  Every referenced
  manifest or pinned external patch file is copied to
  `output-dir/<patch path>` (for example
  `output-dir/patches/woff2/gcc15.patch`).
* `source_element` names the element that actually carries the source
  metadata.  Filter elements such as `xdg-desktop-portal`, `gvfs-daemon` and
  `ibus-daemon` inherit their wrapped element's version, source, refs,
  subprojects, meson options and patches; the original filter path stays in
  `element_path`.
* `meson_options` is `variables.meson-local` after simple `%{var}`
  substitution and shell splitting (quotes are removed, one argv token per
  entry).
* `snaps` lists the local-sources repository directory names whose recipes
  use the module.
* `depends` / `build_depends` / `runtime_depends` are the BuildStream
  element references from the manifest or pinned external element.
* `build_order` is a deterministic topological order of all lockfile
  modules.  Only dependency references that resolve to another lockfile
  module (including external `freedesktop-sdk*.bst:components/...`
  references whose component name is also a lockfile module) add ordering
  edges; external dependencies are otherwise ignored.
* Manifest modules hosted on `gitlab.gnome.org` are resolved with the
  GitLab Tags API from the manifest-pinned version; the manifest version is
  authoritative and the resolver fails if it cannot match an exact tag.
  GitHub release tarball sources are matched to their exact release tag
  and peeled commit with `git ls-remote`.
* Modules needed by the local GNOME snaps but absent from the parsed
  manifest directories are resolved in this order:
  1. Manifest pins outside the parsed directories (for example
     `elements/gnomeos-deps/libfprint.bst`, `fprintd.bst`,
     `alsa-ucm-conf.bst`) are authoritative (`origin: gnome-build-meta`).
  2. Pins from the manifest's `freedesktop-sdk.bst` and
     `freedesktop-sdk-extra.bst` junction elements are fetched into the
     cache and used next (`origin: freedesktop-sdk` or
     `freedesktop-sdk-extra`, with `element_path`/`source_element` like
     `freedesktop-sdk.bst:elements/components/_private/pipewire-base.bst`).
  3. Remaining needed upstream modules are resolved from verified upstream
     mappings.  GitLab-hosted projects use the GitLab Tags API in
     updated-descending order (so the latest stable release tag wins, not
     an old numeric outlier); other hosts use `git ls-remote` with numeric
     semver ordering.  `gcr3` is explicitly pinned to 3.41.2 for the legacy
     gcr-3 libraries used by gnome-keyring/provider snaps while manifest
     `gcr` stays authoritative at 4.4.1.  `provd-snap` explicitly pins a
     branch in `build-provd-from-source.sh`; that ref is resolved to a
     commit and recorded with `tag: null` and the branch in `ref`.
  4. Anything that cannot be resolved is recorded in `unresolved` rather
     than guessed.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import copy
import heapq
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterable

import yaml


GNOME_GITLAB = "https://gitlab.gnome.org"
GITLAB_API = f"{GNOME_GITLAB}/api/v4"
MANIFEST_PROJECT = "GNOME/gnome-build-meta"
MANIFEST_TAG_RE = re.compile(r"^[0-9]+\.[0-9]+(\.[0-9]+)?$")
ELEMENT_DIRS = (
    "elements/core",
    "elements/sdk",
    "elements/core-deps",
    "elements/sdk-deps",
)
DEP_KEYS = ("depends", "build-depends", "runtime-depends")
DEFAULT_CONTEXT = {"channel": "stable", "arch": "x86_64"}

# A couple of GNOME release tarballs have a project path that differs from
# the download directory name.
GNOME_DOWNLOAD_PROJECT_ALIASES = {
    "gnome-console": "console",
    "pyatspi": "pyatspi2",
}

# Required local-sources snap repositories.  The values are the repository
# directory names under local-sources/.
REQUIRED_SNAPS = (
    "gnome-desktop-runtime",
    "ubuntu-desktop-session-snap",
    "ubuntu-desktop-a11y",
    "pipewire-snap",
    "accountsservice-snap",
    "provd-snap",
    "fprintd-snap",
    "boltd-snap",
    "geoclue-snap",
    "colord-snap",
)

# Verified upstream project locations for modules needed by the snaps but
# not present under the parsed gnome-build-meta element directories.
FALLBACK_UPSTREAM_REPOS = {
    "pipewire": "https://gitlab.freedesktop.org/pipewire/pipewire.git",
    "wireplumber": "https://gitlab.freedesktop.org/pipewire/wireplumber.git",
    "accountsservice": "https://gitlab.freedesktop.org/accountsservice/accountsservice.git",
    "geoclue": "https://gitlab.freedesktop.org/geoclue/geoclue.git",
    "speech-dispatcher": "https://github.com/brailcom/speechd.git",
    "espeak-ng": "https://github.com/espeak-ng/espeak-ng.git",
    "fprintd": "https://gitlab.freedesktop.org/libfprint/fprintd.git",
    "libfprint": "https://gitlab.freedesktop.org/libfprint/libfprint.git",
    "xkeyboard-config": "https://gitlab.freedesktop.org/xkeyboard-config/xkeyboard-config.git",
    "alsa-ucm-conf": "https://github.com/alsa-project/alsa-ucm-conf.git",
    "gcr": "https://gitlab.gnome.org/GNOME/gcr.git",
    "gcr3": "https://gitlab.gnome.org/GNOME/gcr.git",
    "gnome-terminal": "https://gitlab.gnome.org/GNOME/gnome-terminal.git",
    "gnome-keyring": "https://gitlab.gnome.org/GNOME/gnome-keyring.git",
    "libgnomekbd": "https://gitlab.gnome.org/GNOME/libgnomekbd.git",
    "libwnck": "https://gitlab.gnome.org/GNOME/libwnck.git",
    "wayland": "https://gitlab.freedesktop.org/wayland/wayland.git",
    "wayland-protocols": "https://gitlab.freedesktop.org/wayland/wayland-protocols.git",
}

FALLBACK_MODULES = tuple(FALLBACK_UPSTREAM_REPOS) + ("provd",)

# Modules that need a specific upstream tag rather than the latest stable
# release (gcr3 is the legacy gcr-3 branch needed by the provider snaps and
# gnome-keyring; manifest gcr stays authoritative at 4.4.1).
PINNED_UPSTREAM_VERSIONS = {
    "gcr3": "3.41.2",
}

FALLBACK_MODULE_DEPENDS = {
    "wireplumber": ["pipewire"],
    "fprintd": ["libfprint"],
    "speech-dispatcher": ["espeak-ng"],
    "gnome-keyring": ["gcr3"],
}

# Modules the runtime recipe builds from upstream even when no Debian
# package name in the current recipe directly maps to them.
SNAP_EXPLICIT_MODULES = {
    "gnome-desktop-runtime": (
        "wayland",
        "wayland-protocols",
        "glycin",
        "libglycin",
        "libglycin-gtk4",
    ),
}

# External pins from the gnome-build-meta junction elements.  The junction
# commit is parsed from elements/freedesktop-sdk*.bst; only these element
# files are fetched into the cache.
EXTERNAL_PIN_ELEMENTS = {
    "freedesktop-sdk": {
        "elements/components/_private/pipewire-base.bst": "pipewire",
        "elements/components/wireplumber.bst": "wireplumber",
        "elements/components/_private/geoclue-base.bst": "geoclue",
        "elements/components/colord.bst": "colord",
        "elements/components/xorg-data-xkeyboard-config.bst": "xkeyboard-config",
        "elements/components/wayland.bst": "wayland",
        "elements/components/wayland-protocols.bst": "wayland-protocols",
    },
    "freedesktop-sdk-extra": {
        "elements/components/accountsservice.bst": "accountsservice",
        "elements/components/speech-dispatcher.bst": "speech-dispatcher",
        "elements/components/espeak-ng.bst": "espeak-ng",
        "elements/components/gcr.bst": "gcr",
    },
}

EXTERNAL_PIN_EXTRA_PATHS = {
    "freedesktop-sdk": [
        "elements/include/cursorpath.yml",
        "patches/pipewire/0001-spa-libcamera-device-0.8-compatibility.patch",
    ],
}

# Manifest elements outside the parsed directories that pin modules needed
# by the snaps (kept out of the main element scan to avoid pulling in the
# unrelated gnomeos-deps device/firmware elements).
MANIFEST_GNOMEOS_PIN_ELEMENTS = {
    "elements/gnomeos-deps/libfprint.bst": "libfprint",
    "elements/gnomeos-deps/fprintd.bst": "fprintd",
    "elements/gnomeos-deps/alsa-ucm-conf.bst": "alsa-ucm-conf",
}

MODULE_ALIASES = {
    "bolt": "boltd",
}

# Debian package / part names in the local-sources snap recipes mapped to
# the upstream module they come from.  A None value means the package is
# intentionally ignored (it is not one of the modules this resolver pins).
PACKAGE_MODULE_MAP: dict[str, str | None] = {
    # GNOME manifest modules used by the snaps.
    "gjs": "gjs",
    "libgjs0": "gjs",
    "gdm3": "gdm",
    "gnome-bluetooth": "gnome-bluetooth",
    "gnome-color-manager": "gnome-color-manager",
    "gnome-control-center": "gnome-control-center",
    "gnome-control-center-data": "gnome-control-center",
    "gnome-desktop": "gnome-desktop",
    "gnome-desktop3-data": "gnome-desktop",
    "gnome-menus": "gnome-menus",
    "gnome-session": "gnome-session",
    "gnome-settings-daemon": "gnome-settings-daemon",
    "gnome-shell": "gnome-shell",
    "gnome-shell-common": "gnome-shell",
    "gsettings-desktop-schemas": "gsettings-desktop-schemas",
    "dconf-gsettings-backend": "dconf",
    "xdg-desktop-portal": "xdg-desktop-portal",
    "xdg-desktop-portal-gnome": "xdg-desktop-portal-gnome",
    "xdg-desktop-portal-gtk": "xdg-desktop-portal-gtk",
    "xdg-user-dirs-gtk": "xdg-user-dirs-gtk",
    "at-spi2-core": "at-spi2-core",
    "at-spi2-common": "at-spi2-core",
    "orca": "orca",
    "colord": "colord",
    "bolt": "boltd",
    "libglib2.0-0t64": "glib",
    "libglib2.0-bin": "glib",
    "libgsound0": "gsound",
    "gsound-tools": "gsound",
    "gir1.2-gsound-1.0": "gsound",
    "libcanberra-pulse": "libcanberra",
    "libsnapd-glib-2-1": "snapd-glib",
    "ibus": "ibus",
    "libgtk-3-0t64": "gtk+-3",
    "libgck-1-0": "gcr3",
    "libgcr-base-3-1": "gcr3",
    "libnma0": "libnma",
    "xbrlapi": "brltty",
    "ubuntu-session": "gnome-session",
    "python3-dasbus": "dasbus",
    "python3-gi": "pygobject",
    "python3-brlapi": "brltty",
    "gir1.2-atspi-2.0": "at-spi2-core",
    "gir1.2-glib-2.0": "glib",
    "gir1.2-gtk-3.0": "gtk+-3",
    "gir1.2-pango-1.0": "pango",
    "libgirepository-2.0-0": "gobject-introspection",
    "libjson-glib-1.0-0": "json-glib",
    "zenity": "zenity",
    "udisks2": "udisks2",
    "upower": "upower",
    # Modules absent from the parsed manifest directories.
    "pipewire-bin": "pipewire",
    "pipewire-pulse": "pipewire",
    "libspa-0.2-bluetooth": "pipewire",
    "wireplumber": "wireplumber",
    "accountsservice": "accountsservice",
    "fprintd": "fprintd",
    "libfprint-2-2": "libfprint",
    "libfprint-2-tod1": "libfprint",
    "geoclue-2.0": "geoclue",
    "speech-dispatcher": "speech-dispatcher",
    "speech-dispatcher-espeak-ng": "speech-dispatcher",
    "speech-dispatcher-audio-plugins": "speech-dispatcher",
    "python3-speechd": "speech-dispatcher",
    "libspeechd2": "speech-dispatcher",
    "espeak-ng-data": "espeak-ng",
    "libespeak-ng1": "espeak-ng",
    "xkb-data": "xkeyboard-config",
    "alsa-ucm-conf": "alsa-ucm-conf",
    "libwayland-client0": "wayland",
    "libwayland-server0": "wayland",
    "libwayland-egl1": "wayland",
    "libwayland-cursor0": "wayland",
    "libwayland-bin": "wayland",
    "libwayland-dev": "wayland",
    "wayland-protocols": "wayland-protocols",
    "glycin-loaders": "glycin",
    "gnome-terminal": "gnome-terminal",
    "gnome-keyring": "gnome-keyring",
    "gkbd-capplet": "libgnomekbd",
    "gir1.2-wnck-3.0": "libwnck",
    "provd": "provd",
}


class ResolutionError(RuntimeError):
    """Raised when resolution cannot proceed without guessing."""


@dataclass(frozen=True)
class TargetConfig:
    name: str
    tag_pattern: re.Pattern[str]
    supported: bool = True
    note: str = ""


TARGETS = {
    "stable": TargetConfig(
        name="stable",
        tag_pattern=MANIFEST_TAG_RE,
    ),
    "beta": TargetConfig(
        name="beta",
        tag_pattern=MANIFEST_TAG_RE,
        supported=False,
        note="beta/edge channel mapping is reserved for a later change",
    ),
    "edge": TargetConfig(
        name="edge",
        tag_pattern=MANIFEST_TAG_RE,
        supported=False,
        note="beta/edge channel mapping is reserved for a later change",
    ),
}


def parse_target(target: str) -> TargetConfig:
    """Return the target configuration, rejecting unimplemented targets."""
    if target not in TARGETS:
        raise ResolutionError(
            f"unknown target {target!r}; known targets: {', '.join(TARGETS)}"
        )
    config = TARGETS[target]
    if not config.supported:
        raise ResolutionError(
            f"target {target!r} is not implemented yet; only 'stable' is supported"
            + (f" ({config.note})" if config.note else "")
        )
    return config


def _version_sort_key(version: str) -> tuple[int, ...]:
    parts = tuple(int(part) for part in version.split("."))
    return parts + (0,) * max(0, 3 - len(parts))


def select_latest_stable_tag(
    tags: Iterable[dict[str, Any]],
    tag_pattern: re.Pattern[str] = MANIFEST_TAG_RE,
) -> dict[str, Any]:
    """Pick the highest numeric stable tag; timestamps are never used."""
    candidates: list[tuple[tuple[int, ...], str, dict[str, Any]]] = []
    for tag in tags:
        if not isinstance(tag, dict):
            continue
        name = tag.get("name")
        if not isinstance(name, str) or not tag_pattern.fullmatch(name):
            continue
        candidates.append((_version_sort_key(name), name, tag))
    if not candidates:
        raise ResolutionError("no stable numeric gnome-build-meta tag found")
    candidates.sort(key=lambda item: (item[0], item[1]))
    return candidates[-1][2]


def normalize_tag_version(tag: str, project_name: str) -> str:
    """Normalize common GNOME GitLab tag spellings to a bare version."""
    value = tag
    for separator in ("-", "_"):
        prefix = project_name + separator
        if value.lower().startswith(prefix.lower()):
            value = value[len(prefix):]
            break
    if re.match(r"^[vV]\d", value):
        value = value[1:]
    if re.fullmatch(r"\d+(?:_\d+)+", value):
        value = value.replace("_", ".")
    return value


def normalize_manifest_tag_version(tag: str) -> str:
    value = tag
    if re.match(r"^[vV]\d", value):
        value = value[1:]
    return value


def match_project_version(
    tags: Iterable[tuple[str, str]],
    project_path: str,
    version: str,
    context: str = "",
) -> dict[str, str]:
    """Match a manifest-pinned version to an exact tag and commit."""
    tags = list(tags)
    exact = [(name, commit) for name, commit in tags if name == version]
    if exact:
        return {"tag": exact[0][0], "commit": exact[0][1]}

    project_name = project_path.rsplit("/", 1)[-1]
    matches = [
        (name, commit)
        for name, commit in tags
        if normalize_tag_version(name, project_name) == version
    ]
    if len(matches) == 1:
        return {"tag": matches[0][0], "commit": matches[0][1]}
    where = f" ({context})" if context else ""
    if len(matches) > 1:
        names = ", ".join(name for name, _ in matches)
        raise ResolutionError(
            f"ambiguous GitLab tags for {project_path} version {version!r}{where}: {names}"
        )
    raise ResolutionError(
        f"cannot match manifest version {version!r} for {project_path}{where}: "
        "no exact or normalized GitLab tag found"
    )


def match_project_commit(
    tags: Iterable[tuple[str, str]],
    project_path: str,
    commit: str,
    context: str = "",
) -> dict[str, str]:
    matches = [(name, sha) for name, sha in tags if sha == commit]
    if len(matches) == 1:
        return {"tag": matches[0][0], "commit": matches[0][1]}
    where = f" ({context})" if context else ""
    if len(matches) > 1:
        names = ", ".join(name for name, _ in matches)
        raise ResolutionError(
            f"commit {commit} for {project_path} matches multiple GitLab tags{where}: {names}"
        )
    raise ResolutionError(
        f"cannot map manifest commit {commit} for {project_path} to a GitLab tag{where}"
    )


def _stable_repo_tag_candidates(
    tags: Iterable[tuple[str, str]],
) -> list[tuple[tuple[int, ...], str, str, str]]:
    """Return (sort-key, version, tag, commit) for stable numeric tags."""
    candidates: list[tuple[tuple[int, ...], str, str, str]] = []
    pattern = re.compile(r"^[vV]?([0-9]+(?:\.[0-9]+)+)$")
    for name, commit in tags:
        match = pattern.fullmatch(name)
        if not match:
            continue
        version = match.group(1)
        candidates.append((_version_sort_key(version), version, name, commit))
    return candidates


def select_latest_semver_tag(
    tags: Iterable[tuple[str, str]],
    repo_url: str,
) -> dict[str, str]:
    candidates = _stable_repo_tag_candidates(tags)
    if not candidates:
        raise ResolutionError(f"no stable numeric tags found for {repo_url}")
    candidates.sort(key=lambda item: (item[0], item[2]))
    _, version, tag, commit = candidates[-1]
    return {"version": version, "tag": tag, "commit": commit}


def select_first_stable_repo_tag(
    tags: Iterable[tuple[str, str]],
    repo_url: str,
) -> dict[str, str]:
    """Pick the first stable numeric tag in API order (updated desc)."""
    candidates = _stable_repo_tag_candidates(tags)
    if not candidates:
        raise ResolutionError(f"no stable numeric tags found for {repo_url}")
    _, version, tag, commit = candidates[0]
    return {"version": version, "tag": tag, "commit": commit}


def _gitlab_token_for_host(host: str) -> str | None:
    """Find an optional API token from the environment or glab config.

    Anonymous GNOME GitLab API access is heavily rate limited, so the
    resolver uses GITLAB_TOKEN/GLAB_TOKEN or the matching glab-cli host
    token when available.  No token is required for unit tests.
    """
    for variable in ("GITLAB_TOKEN", "GLAB_TOKEN"):
        token = os.environ.get(variable)
        if token:
            return token
    config_path = Path.home() / ".config" / "glab-cli" / "config.yml"
    if not config_path.is_file():
        return None
    try:
        config = yaml.safe_load(config_path.read_text(encoding="utf-8"))
        hosts = config.get("hosts", {}) if isinstance(config, dict) else {}
        entry = hosts.get(host, {}) if isinstance(hosts, dict) else {}
        token = entry.get("token") if isinstance(entry, dict) else None
        return str(token) if token else None
    except Exception:  # noqa: BLE001 - token discovery is best effort
        return None


class GitLabClient:
    """Small paginated GitLab v4 API client using only the stdlib."""

    def __init__(self, api_base: str = GITLAB_API, timeout: int = 60):
        self.api_base = api_base.rstrip("/")
        self.timeout = timeout
        self._project_tags_cache: dict[str, list[dict[str, Any]]] = {}
        host = urllib.parse.urlparse(self.api_base).hostname or ""
        self.token = _gitlab_token_for_host(host)

    def _get_json(self, url: str) -> tuple[Any, Any]:
        headers = {
            "Accept": "application/json",
            "User-Agent": "gnome-upstream-resolve/1",
        }
        if self.token:
            headers["PRIVATE-TOKEN"] = self.token
        request = urllib.request.Request(url, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=self.timeout) as response:
                body = response.read()
                response_headers = response.headers
        except urllib.error.HTTPError as error:
            if error.code == 429:
                retry_after = error.headers.get("Retry-After")
                hint = (
                    " (set GITLAB_TOKEN or configure glab for this host)"
                    if not self.token
                    else ""
                )
                wait = f"; retry after {retry_after}s" if retry_after else ""
                raise ResolutionError(
                    f"GitLab API rate limited (429): {url}{wait}{hint}"
                ) from error
            raise ResolutionError(
                f"GitLab API request failed ({error.code}): {url}"
            ) from error
        except Exception as error:  # noqa: BLE001 - report the failing URL clearly
            raise ResolutionError(f"GitLab API request failed: {url}: {error}") from error
        try:
            return json.loads(body), response_headers
        except json.JSONDecodeError as error:
            raise ResolutionError(f"invalid JSON from GitLab API: {url}") from error

    def get_paginated(self, path: str, params: dict[str, Any] | None = None) -> list[Any]:
        results: list[Any] = []
        page = 1
        while True:
            query = dict(params or {})
            query.update({"per_page": 100, "page": page})
            url = f"{self.api_base}{path}?{urllib.parse.urlencode(query)}"
            data, headers = self._get_json(url)
            if not isinstance(data, list):
                raise ResolutionError(f"expected a JSON list from GitLab API: {url}")
            results.extend(data)
            next_page = headers.get("X-Next-Page") if headers is not None else None
            if not next_page:
                break
            try:
                next_number = int(next_page)
            except (TypeError, ValueError):
                break
            if next_number <= page:
                break
            page = next_number
        return results

    def project_tags(self, project_path: str) -> list[dict[str, Any]]:
        if project_path not in self._project_tags_cache:
            path = (
                "/projects/"
                + urllib.parse.quote(project_path, safe="")
                + "/repository/tags"
            )
            self._project_tags_cache[project_path] = self.get_paginated(
                path, {"order_by": "updated", "sort": "desc"}
            )
        return self._project_tags_cache[project_path]


class GnomeTagResolver:
    """Resolve GNOME GitLab versions and upstream fallback repository tags."""

    def __init__(self, client: GitLabClient | None = None):
        self.client = client or GitLabClient()
        self._clients: dict[str, GitLabClient] = {self.client.api_base: self.client}
        self._project_tags: dict[str, list[tuple[str, str]]] = {}

    def manifest_tags(self) -> list[dict[str, Any]]:
        return self.client.project_tags(MANIFEST_PROJECT)

    def _fetch_project_tags(self, project_path: str) -> list[tuple[str, str]]:
        tags = self.client.project_tags(project_path)
        return [
            (tag["name"], tag["commit"]["id"])
            for tag in tags
            if isinstance(tag, dict)
            and isinstance(tag.get("name"), str)
            and isinstance(tag.get("commit"), dict)
            and isinstance(tag["commit"].get("id"), str)
        ]

    def prefetch_projects(self, project_paths: Iterable[str]) -> None:
        needed = sorted(
            project
            for project in set(project_paths)
            if project not in self._project_tags
        )
        if not needed:
            return
        results: dict[str, list[tuple[str, str]]] = {}
        errors: list[ResolutionError] = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            futures = {
                pool.submit(self._fetch_project_tags, project): project
                for project in needed
            }
            for future in concurrent.futures.as_completed(futures):
                project = futures[future]
                try:
                    results[project] = future.result()
                except ResolutionError as error:
                    errors.append(error)
        if errors:
            raise errors[0]
        self._project_tags.update(results)

    def project_tags(self, project_path: str) -> list[tuple[str, str]]:
        if project_path not in self._project_tags:
            self._project_tags[project_path] = self._fetch_project_tags(project_path)
        return self._project_tags[project_path]

    def resolve_project_version(
        self, project_path: str, version: str, context: str = ""
    ) -> dict[str, str]:
        return match_project_version(
            self.project_tags(project_path), project_path, version, context
        )

    def resolve_project_commit(
        self, project_path: str, commit: str, context: str = ""
    ) -> dict[str, str]:
        return match_project_commit(
            self.project_tags(project_path), project_path, commit, context
        )

    def _gitlab_client_for(self, repo_url: str) -> tuple[GitLabClient, str] | None:
        parsed = urllib.parse.urlparse(repo_url)
        host = parsed.hostname or ""
        if not host.startswith("gitlab."):
            return None
        api_base = f"https://{host}/api/v4"
        client = self._clients.get(api_base)
        if client is None:
            client = GitLabClient(api_base=api_base)
            self._clients[api_base] = client
        project_path = parsed.path.lstrip("/")
        if project_path.endswith(".git"):
            project_path = project_path[:-4]
        return client, project_path

    def repo_tags(self, repo_url: str) -> list[tuple[str, str]]:
        gitlab = self._gitlab_client_for(repo_url)
        if gitlab is not None:
            client, project_path = gitlab
            tags = client.project_tags(project_path)
            return [
                (tag["name"], tag["commit"]["id"])
                for tag in tags
                if isinstance(tag, dict)
                and isinstance(tag.get("name"), str)
                and isinstance(tag.get("commit"), dict)
                and isinstance(tag["commit"].get("id"), str)
            ]
        return git_ls_remote_tags(repo_url)

    def latest_stable_repo_tag(self, repo_url: str) -> dict[str, str]:
        gitlab = self._gitlab_client_for(repo_url)
        if gitlab is not None:
            # GitLab returns tags ordered by updated/commit date descending;
            # using that order avoids picking an old outlier numeric tag such
            # as gnome-terminal's 3.97.0 development tag over 3.60.0.
            return select_first_stable_repo_tag(self.repo_tags(repo_url), repo_url)
        return select_latest_semver_tag(git_ls_remote_tags(repo_url), repo_url)

    def resolve_repo_tag(
        self, repo_url: str, tag: str, context: str = ""
    ) -> dict[str, str]:
        """Resolve an exact tag in a non-GNOME GitLab or GitHub repository."""
        gitlab = self._gitlab_client_for(repo_url)
        if gitlab is not None:
            client, project_path = gitlab
            tags = [
                (item["name"], item["commit"]["id"])
                for item in client.project_tags(project_path)
                if isinstance(item, dict)
                and isinstance(item.get("name"), str)
                and isinstance(item.get("commit"), dict)
                and isinstance(item["commit"].get("id"), str)
            ]
        else:
            tags = git_ls_remote_tags(repo_url)
        for name, commit in tags:
            if name == tag:
                return {"tag": name, "commit": commit}
        where = f" ({context})" if context else ""
        raise ResolutionError(
            f"cannot resolve tag {tag!r} in {repo_url}{where}: tag not found"
        )

    def resolve_repo_ref(self, repo_url: str, ref: str) -> dict[str, str]:
        lines = git_ls_remote(repo_url)
        refs: dict[str, str] = {}
        for line in lines:
            if "\t" not in line:
                continue
            sha, name = line.split("\t", 1)
            refs[name] = sha
        candidates = (
            f"refs/heads/{ref}",
            f"refs/tags/{ref}",
            f"refs/tags/{ref}^{{}}",
            ref,
        )
        for candidate in candidates:
            if candidate in refs:
                is_tag = candidate.startswith("refs/tags/")
                if is_tag:
                    peeled = refs.get(f"refs/tags/{ref}^{{}}")
                    commit = peeled or refs.get(f"refs/tags/{ref}", refs[candidate])
                else:
                    commit = refs[candidate]
                return {
                    "commit": commit,
                    "tag": ref if is_tag else "",
                    "ref": ref,
                }
        raise ResolutionError(f"cannot resolve ref {ref!r} in {repo_url}")


def _run_git(args: list[str], timeout: int = 90) -> str:
    env = dict(os.environ)
    env["GIT_TERMINAL_PROMPT"] = "0"
    try:
        result = subprocess.run(
            ["git", *args],
            check=False,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ResolutionError(f"git {' '.join(args[:2])} failed: {error}") from error
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip()
        raise ResolutionError(f"git {' '.join(args[:2])} failed: {detail}")
    return result.stdout


def git_ls_remote(repo_url: str) -> list[str]:
    output = _run_git(["ls-remote", repo_url])
    return [line for line in output.splitlines() if line.strip()]


def git_ls_remote_tags(repo_url: str) -> list[tuple[str, str]]:
    lines = git_ls_remote(repo_url)
    tags: dict[str, str] = {}
    for line in lines:
        if "\t" not in line:
            continue
        sha, ref = line.split("\t", 1)
        if not ref.startswith("refs/tags/"):
            continue
        name = ref[len("refs/tags/"):]
        if name.endswith("^{}"):
            base = name[:-3]
            tags[base] = sha  # peeled commit wins over the tag object id
        else:
            tags.setdefault(name, sha)
    return sorted(tags.items())


def manifest_tarball_url(tag: str) -> str:
    return (
        f"{GNOME_GITLAB}/GNOME/gnome-build-meta/-/archive/"
        f"{urllib.parse.quote(tag, safe='')}/gnome-build-meta-{tag}.tar.gz"
    )


def _download_file(url: str, destination: Path, timeout: int = 120) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary_name = tempfile.mkstemp(
        dir=destination.parent, prefix=destination.name + ".", suffix=".part"
    )
    try:
        request = urllib.request.Request(
            url, headers={"User-Agent": "gnome-upstream-resolve/1"}
        )
        with os.fdopen(fd, "wb") as output:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                shutil.copyfileobj(response, output)
        os.replace(temporary_name, destination)
    except Exception as error:  # noqa: BLE001 - keep the failing URL in the message
        try:
            os.unlink(temporary_name)
        except OSError:
            pass
        raise ResolutionError(f"failed to download {url}: {error}") from error


def _extract_tarball(archive: Path, destination: Path) -> Path:
    destination.mkdir(parents=True, exist_ok=True)
    try:
        with tarfile.open(archive, "r:*") as handle:
            try:
                handle.extractall(destination, filter="data")
            except TypeError:
                handle.extractall(destination)
    except (OSError, tarfile.TarError) as error:
        raise ResolutionError(f"failed to extract {archive}: {error}") from error
    entries = sorted(path for path in destination.iterdir() if not path.name.startswith("."))
    if len(entries) == 1 and entries[0].is_dir():
        return entries[0]
    return destination


def ensure_manifest_extracted(
    cache_dir: Path,
    tag: str,
    downloader: Callable[[str, Path], None] = _download_file,
) -> Path:
    archive = cache_dir / f"gnome-build-meta-{tag}.tar.gz"
    project_dir = cache_dir / f"gnome-build-meta-{tag}"
    ready = project_dir / ".resolver-ready"
    if ready.is_file():
        return project_dir
    if not archive.is_file() or archive.stat().st_size == 0:
        downloader(manifest_tarball_url(tag), archive)
    temp_dir = Path(tempfile.mkdtemp(dir=cache_dir, prefix=f".extract-{tag}-"))
    try:
        extracted = _extract_tarball(archive, temp_dir)
        if project_dir.exists():
            shutil.rmtree(project_dir)
        shutil.move(str(extracted), str(project_dir))
        ready.write_text(f"{tag}\n", encoding="utf-8")
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)
    return project_dir


def ensure_git_checkout(
    cache_dir: Path,
    key: str,
    repo_url: str,
    commit: str,
    paths: Iterable[str],
) -> Path:
    """Fetch a sparse checkout of selected files at a pinned commit."""
    external_root = cache_dir / "external"
    external_root.mkdir(parents=True, exist_ok=True)
    requested_paths = list(paths)
    checkout = external_root / f"{key}-{commit[:12]}"
    ready = checkout / ".resolver-ready"
    if (
        ready.is_file()
        and ready.read_text(encoding="utf-8").strip() == commit
        and all((checkout / path).exists() for path in requested_paths)
    ):
        return checkout
    temp_parent = Path(tempfile.mkdtemp(dir=external_root, prefix=f".{key}-"))
    repo_dir = temp_parent / "repo"
    try:
        _run_git(
            [
                "clone",
                "--quiet",
                "--depth",
                "1",
                "--filter=blob:none",
                "--no-checkout",
                repo_url,
                str(repo_dir),
            ]
        )
        _run_git(["-C", str(repo_dir), "fetch", "--quiet", "--depth", "1", "origin", commit])
        tree = set(
            _run_git(
                ["-C", str(repo_dir), "ls-tree", "-r", "--name-only", "FETCH_HEAD"]
            ).splitlines()
        )
        existing = [path for path in requested_paths if path in tree]
        if not existing:
            raise ResolutionError(
                f"none of the pinned element paths exist in {repo_url}@{commit}"
            )
        _run_git(
            ["-C", str(repo_dir), "checkout", "--quiet", "FETCH_HEAD", "--", *existing]
        )
        shutil.rmtree(repo_dir / ".git", ignore_errors=True)
        if checkout.exists():
            shutil.rmtree(checkout)
        shutil.move(str(repo_dir), str(checkout))
        (checkout / ".resolver-ready").write_text(commit + "\n", encoding="utf-8")
    except Exception:
        shutil.rmtree(temp_parent, ignore_errors=True)
        raise
    finally:
        shutil.rmtree(temp_parent, ignore_errors=True)
    return checkout


def _load_yaml(path: Path) -> Any:
    try:
        return yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    except OSError as error:
        raise ResolutionError(f"cannot read {path}: {error}") from error
    except yaml.YAMLError as error:
        raise ResolutionError(f"cannot parse YAML {path}: {error}") from error


def _as_list(value: Any) -> list[Any]:
    if value is None:
        return []
    if isinstance(value, list):
        return list(value)
    return [value]


def _dep_list(value: Any) -> list[str]:
    """Flatten a BuildStream dependency field into string references."""
    if value is None:
        return []
    if isinstance(value, str):
        return [value]
    if isinstance(value, list):
        result: list[str] = []
        for item in value:
            if isinstance(item, str):
                result.append(item)
            elif isinstance(item, dict):
                # BuildStream list modifiers such as (>) and (<) hold lists
                # of dependencies.  Include-file mappings (filename/config)
                # are ignored here.
                if any(str(key).startswith("(") for key in item):
                    for sub_value in item.values():
                        result.extend(_dep_list(sub_value))
        return result
    if isinstance(value, dict):
        if any(str(key).startswith("(") for key in value):
            result: list[str] = []
            for sub_value in value.values():
                result.extend(_dep_list(sub_value))
            return result
    return []


def _merge_variables(base: Any, override: Any) -> dict[str, Any]:
    if not isinstance(base, dict):
        base = {}
    if not isinstance(override, dict):
        return dict(base)
    result = dict(base)
    for key, value in override.items():
        if key in result and isinstance(result[key], list) and isinstance(value, list):
            result[key] = result[key] + value
        elif key in result and isinstance(result[key], dict) and isinstance(value, dict):
            result[key] = _merge_variables(result[key], value)
        else:
            result[key] = value
    return result


def _merge_element_data(base: Any, override: Any) -> dict[str, Any]:
    if not isinstance(base, dict):
        base = {}
    if not isinstance(override, dict):
        return dict(base)
    result = dict(base)
    for key, value in override.items():
        if key in DEP_KEYS:
            result[key] = _dep_list(result.get(key)) + _dep_list(value)
        elif key == "sources":
            result[key] = _as_list(result.get(key)) + _as_list(value)
        elif key == "variables":
            result[key] = _merge_variables(result.get(key), value)
        elif isinstance(result.get(key), dict) and isinstance(value, dict):
            result[key] = _merge_element_data(result[key], value)
        else:
            result[key] = value
    return result


def _resolve_list_includes(
    project_root: Path,
    value: Any,
    seen: tuple[str, ...],
) -> Any:
    if isinstance(value, list):
        result: list[Any] = []
        for item in value:
            if isinstance(item, dict) and set(item) == {"(@)"}:
                includes = item["(@)"]
                for include_path in _as_list(includes):
                    included = load_element_yaml(project_root, str(include_path), seen)
                    if isinstance(included, list):
                        result.extend(included)
                    else:
                        result.append(included)
            else:
                result.append(_resolve_list_includes(project_root, item, seen))
        return result
    if isinstance(value, dict):
        if set(value) == {"(@)"}:
            includes = value["(@)"]
            if isinstance(includes, str):
                return load_element_yaml(project_root, includes, seen)
            return [
                load_element_yaml(project_root, str(include_path), seen)
                for include_path in _as_list(includes)
            ]
        return {
            key: _resolve_list_includes(project_root, item, seen)
            for key, item in value.items()
        }
    return value


def load_element_yaml(
    project_root: Path,
    relative_path: str,
    seen: tuple[str, ...] = (),
) -> Any:
    """Load a BuildStream YAML file with `(@)` includes resolved."""
    if relative_path in seen:
        raise ResolutionError(
            "recursive BuildStream include: " + " -> ".join((*seen, relative_path))
        )
    path = project_root / relative_path
    data = _load_yaml(path)
    if not isinstance(data, dict):
        return _resolve_list_includes(project_root, data, (*seen, relative_path))
    next_seen = (*seen, relative_path)
    includes = data.pop("(@)", None)
    merged: Any = {}
    if includes is not None:
        for include_path in _as_list(includes):
            included = load_element_yaml(project_root, str(include_path), next_seen)
            merged = _merge_element_data(merged, included)
    data = _resolve_list_includes(project_root, data, next_seen)
    return _merge_element_data(merged, data)


def _eval_condition(expression: str, context: dict[str, str]) -> bool:
    expression = expression.strip()
    match = re.fullmatch(r"([A-Za-z0-9_-]+)\s*==\s*[\"']([^\"']*)[\"']", expression)
    if match:
        return context.get(match.group(1)) == match.group(2)
    match = re.fullmatch(r"([A-Za-z0-9_-]+)\s*!=\s*[\"']([^\"']*)[\"']", expression)
    if match:
        return context.get(match.group(1)) != match.group(2)
    match = re.fullmatch(r"([A-Za-z0-9_-]+)\s+in\s+\[(.*)\]", expression)
    if match:
        values = re.findall(r"[\"']([^\"']*)[\"']", match.group(2))
        return context.get(match.group(1)) in values
    return False


def resolve_variables(
    raw: Any,
    context: dict[str, str] | None = None,
) -> dict[str, str]:
    if not isinstance(raw, dict):
        return {}
    context = dict(DEFAULT_CONTEXT if context is None else context)
    result: dict[str, str] = {}
    conditionals = raw.get("(?)")
    for key, value in raw.items():
        if key in ("(?)", "(@)"):
            continue
        if isinstance(value, (str, int, float, bool)):
            result[str(key)] = str(value)
    if isinstance(conditionals, list):
        for entry in conditionals:
            if not isinstance(entry, dict):
                continue
            for condition, overrides in entry.items():
                if _eval_condition(str(condition), context) and isinstance(overrides, dict):
                    for key, value in overrides.items():
                        if isinstance(value, (str, int, float, bool)):
                            result[str(key)] = str(value)
    return result


def substitute_variables(text: str, variables: dict[str, str]) -> str:
    pattern = re.compile(r"%\{([A-Za-z0-9_-]+)\}")
    current = text
    for _ in range(10):
        def replace(match: re.Match[str]) -> str:
            name = match.group(1)
            return variables.get(name, match.group(0))
        updated = pattern.sub(replace, current)
        if updated == current:
            break
        current = updated
    return current


def load_aliases(project_root: Path) -> dict[str, str]:
    aliases_path = project_root / "include" / "aliases.yml"
    if not aliases_path.is_file():
        return {}
    data = _load_yaml(aliases_path)
    aliases = data.get("aliases") if isinstance(data, dict) else None
    if not isinstance(aliases, dict):
        return {}
    return {str(key): str(value) for key, value in aliases.items()}


def load_project_variables(project_root: Path) -> dict[str, str]:
    project_conf = project_root / "project.conf"
    if not project_conf.is_file():
        return {}
    data = _load_yaml(project_conf)
    variables = data.get("variables") if isinstance(data, dict) else None
    resolved = resolve_variables(variables)
    return resolved


def expand_source_url(url: str, aliases: dict[str, str], variables: dict[str, str]) -> str:
    url = substitute_variables(url, variables)
    if "://" not in url and ":" in url:
        prefix, rest = url.split(":", 1)
        if prefix in aliases:
            url = aliases[prefix] + rest
    return url


def parse_tar_version(url: str) -> str | None:
    path = urllib.parse.urlparse(url).path
    filename = path.rsplit("/", 1)[-1]
    stem = re.sub(r"\.(?:tar\.(?:xz|gz|bz2|lzma|zst)|tgz|tar)$", "", filename)
    stem = re.sub(r"\.source$", "", stem)
    match = re.match(r"^(.+?)-([0-9][0-9A-Za-z.+~_-]*)$", stem)
    if match:
        return match.group(2)
    match = re.search(r"([0-9]+(?:\.[0-9]+)+)", stem)
    return match.group(1) if match else None


def parse_git_ref(raw_ref: str) -> tuple[str | None, str | None]:
    """Split a BuildStream git ref into (tag, commit)."""
    match = re.fullmatch(r"(.+)-\d+-g([0-9a-f]{7,40})", raw_ref)
    if match:
        return match.group(1), match.group(2)
    if re.fullmatch(r"[0-9a-f]{40}", raw_ref):
        return None, raw_ref
    match = re.search(r"-g([0-9a-f]{7,40})$", raw_ref)
    if match:
        return raw_ref[: match.start()], match.group(1)
    return None, None


def _parse_patch_source(project_root: Path, patch_path: str) -> list[str]:
    source = project_root / patch_path
    if not source.exists():
        raise ResolutionError(f"manifest patch path not found: {patch_path}")
    if source.is_dir():
        files = sorted(path for path in source.rglob("*") if path.is_file())
        return [path.relative_to(project_root).as_posix() for path in files]
    return [patch_path]


def _copy_patch_file(
    project_root: Path,
    output_dir: Path,
    relative_patch: str,
) -> str:
    source = project_root / relative_patch
    patch_relative = Path(relative_patch)
    if patch_relative.parts and patch_relative.parts[0] == "patches":
        patch_relative = Path(*patch_relative.parts[1:])
    destination = output_dir / "patches" / patch_relative
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, destination)
    return (Path("patches") / patch_relative).as_posix()


def _parse_subproject(
    source: dict[str, Any],
    aliases: dict[str, str],
    variables: dict[str, str],
) -> dict[str, Any] | None:
    kind = source.get("kind")
    if kind not in ("git_repo", "git", "git_module"):
        return None
    raw_url = source.get("url")
    if not isinstance(raw_url, str):
        return None
    repo_url = expand_source_url(raw_url, aliases, variables)
    raw_ref = str(source.get("ref", ""))
    tag, commit = parse_git_ref(raw_ref)
    directory = source.get("directory") or source.get("path")
    if directory:
        name = Path(str(directory).rstrip("/")).name
    else:
        name = repo_url.rstrip("/").rsplit("/", 1)[-1]
        if name.endswith(".git"):
            name = name[:-4]
    return {
        "name": name,
        "directory": str(directory) if directory else None,
        "repo_url": repo_url,
        "ref": raw_ref,
        "commit": commit,
    }


def parse_element(
    project_root: Path,
    relative_path: str,
    aliases: dict[str, str],
    base_variables: dict[str, str],
) -> tuple[dict[str, Any], dict[str, Any] | None]:
    """Parse one element; return (module dict, pending GNOME tag task)."""
    data = load_element_yaml(project_root, relative_path)
    if not isinstance(data, dict):
        raise ResolutionError(f"element is not a YAML mapping: {relative_path}")

    name = Path(relative_path).stem
    context = dict(DEFAULT_CONTEXT)
    if "branch" in base_variables:
        context["branch"] = base_variables["branch"]
    variables = resolve_variables(data.get("variables"), context)
    all_variables = dict(base_variables)
    all_variables.update(variables)

    meson_options: list[str] = []
    meson_local = variables.get("meson-local")
    if isinstance(meson_local, str) and meson_local.strip():
        meson_local = substitute_variables(meson_local, all_variables)
        try:
            meson_options = shlex.split(meson_local)
        except ValueError as error:
            raise ResolutionError(
                f"cannot parse meson-local for {relative_path}: {error}"
            ) from error

    raw_sources = data.get("sources") or []
    if isinstance(raw_sources, dict):
        raw_sources = [raw_sources]
    sources = [source for source in raw_sources if isinstance(source, dict)]

    patch_paths: list[str] = []
    for source in sources:
        kind = source.get("kind")
        if kind == "patch":
            path = source.get("path")
            if isinstance(path, str):
                patch_paths.extend(_parse_patch_source(project_root, path))
        elif kind == "patch_queue":
            path = source.get("path")
            if isinstance(path, str):
                patch_paths.extend(_parse_patch_source(project_root, path))

    primary: dict[str, Any] | None = None
    subprojects: list[dict[str, Any]] = []
    for source in sources:
        kind = source.get("kind")
        if kind in ("patch", "patch_queue", "local", "cargo2"):
            continue
        if kind in ("git_repo", "git", "git_module"):
            directory = source.get("directory") or source.get("path")
            if kind == "git_module" or directory or primary is not None:
                subproject = _parse_subproject(source, aliases, all_variables)
                if subproject is not None:
                    subprojects.append(subproject)
                continue
            if primary is None:
                primary = source
            continue
        if kind == "remote":
            # Subproject tarball caches (packagecache) are not primary sources.
            if source.get("directory") or source.get("path"):
                continue
        if primary is None and kind in ("tar", "anitya", "pypi"):
            primary = source

    module: dict[str, Any] = {
        "name": name,
        "origin": "gnome-build-meta",
        "kind": data.get("kind"),
        "element_path": relative_path,
        "source_element": relative_path if primary is not None else None,
        "version": None,
        "repo_url": None,
        "tag": None,
        "commit": None,
        "ref": None,
        "tar_url": None,
        "tar_sha256": None,
        "subprojects": subprojects,
        "meson_options": meson_options,
        "patches": [],
        "depends": _dep_list(data.get("depends")),
        "build_depends": _dep_list(data.get("build-depends")),
        "runtime_depends": _dep_list(data.get("runtime-depends")),
        "snaps": [],
    }
    pending: dict[str, Any] | None = None
    if primary is not None:
        kind = primary.get("kind")
        if kind in ("tar", "anitya", "pypi"):
            raw_ref = primary.get("ref")
            if kind == "anitya":
                if not isinstance(raw_ref, dict):
                    raise ResolutionError(f"missing anitya ref in {relative_path}")
                version = raw_ref.get("version")
                version_str = str(version) if version is not None else None
                raw_url = primary.get("url")
                if not isinstance(raw_url, str):
                    raise ResolutionError(f"missing anitya url in {relative_path}")
                raw_url = raw_url.replace("{version}", version_str or "")
                tar_url = expand_source_url(raw_url, aliases, all_variables)
                sha256 = raw_ref.get("sha256sum") or raw_ref.get("sha256")
                module["version"] = version_str
                module["tar_url"] = tar_url
                module["tar_sha256"] = str(sha256) if sha256 else None
            elif kind == "pypi":
                if not isinstance(raw_ref, dict):
                    raise ResolutionError(f"missing pypi ref in {relative_path}")
                suffix = raw_ref.get("suffix")
                if not isinstance(suffix, str):
                    raise ResolutionError(f"missing pypi suffix in {relative_path}")
                filename = suffix.rsplit("/", 1)[-1]
                match = re.match(r"^(.+?)-([0-9][^-]*)\.(?:tar\.gz|zip|whl)$", filename)
                version_str = match.group(2) if match else None
                module["version"] = version_str
                module["tar_url"] = "https://files.pythonhosted.org/packages/" + suffix
                sha256 = raw_ref.get("sha256sum")
                module["tar_sha256"] = str(sha256) if sha256 else None
            else:
                raw_url = primary.get("url")
                if not isinstance(raw_url, str):
                    raise ResolutionError(f"missing tar url in {relative_path}")
                tar_url = expand_source_url(raw_url, aliases, all_variables)
                version_str = parse_tar_version(tar_url)
                module["version"] = version_str
                module["tar_url"] = tar_url
                module["tar_sha256"] = str(raw_ref) if raw_ref else None
                download_match = re.match(
                    r"^https://download\.gnome\.org/sources/([^/]+)/", tar_url
                )
                if download_match:
                    download_project = download_match.group(1)
                    gnome_project = GNOME_DOWNLOAD_PROJECT_ALIASES.get(
                        download_project, download_project
                    )
                    project_path = f"GNOME/{gnome_project}"
                    module["repo_url"] = (
                        f"https://gitlab.gnome.org/{project_path}.git"
                    )
                    if version_str is None:
                        raise ResolutionError(
                            f"cannot determine version from tar URL in {relative_path}: {tar_url}"
                        )
                    pending = {
                        "module": name,
                        "kind": "version",
                        "project_path": project_path,
                        "version": version_str,
                        "expected_commit": None,
                        "context": relative_path,
                    }
                else:
                    github_release = re.match(
                        r"^https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/",
                        tar_url,
                    )
                    if github_release:
                        owner, repo, tag_raw = github_release.groups()
                        repo_url = f"https://github.com/{owner}/{repo}.git"
                        module["repo_url"] = repo_url
                        module["tag"] = tag_raw
                        pending = {
                            "module": name,
                            "kind": "repo_tag",
                            "repo_url": repo_url,
                            "tag": tag_raw,
                            "context": relative_path,
                        }
        elif kind in ("git_repo", "git"):
            raw_url = primary.get("url")
            if not isinstance(raw_url, str):
                raise ResolutionError(f"missing git url in {relative_path}")
            repo_url = expand_source_url(raw_url, aliases, all_variables)
            raw_ref = str(primary.get("ref", ""))
            tag_raw, commit_raw = parse_git_ref(raw_ref)
            version_str = (
                normalize_manifest_tag_version(tag_raw) if tag_raw else None
            )
            module["repo_url"] = repo_url
            module["ref"] = raw_ref
            module["tag"] = tag_raw
            module["commit"] = commit_raw
            module["version"] = version_str
            parsed = urllib.parse.urlparse(repo_url)
            if (parsed.hostname or "") == "gitlab.gnome.org":
                project_path = parsed.path.lstrip("/")
                if project_path.endswith(".git"):
                    project_path = project_path[:-4]
                if version_str is not None:
                    pending = {
                        "module": name,
                        "kind": "version",
                        "project_path": project_path,
                        "version": version_str,
                        "expected_commit": commit_raw,
                        "context": relative_path,
                    }
                elif commit_raw is not None:
                    pending = {
                        "module": name,
                        "kind": "commit",
                        "project_path": project_path,
                        "version": None,
                        "expected_commit": commit_raw,
                        "context": relative_path,
                    }
                else:
                    raise ResolutionError(
                        f"cannot map git ref {raw_ref!r} in {relative_path} to a tag or commit"
                    )

    return module, pending


SOURCE_FIELDS = (
    "version",
    "repo_url",
    "tag",
    "commit",
    "ref",
    "tar_url",
    "tar_sha256",
    "subprojects",
    "meson_options",
    "patches",
)


def _copy_element_patches(
    project_root: Path,
    relative_path: str,
    output_dir: Path,
) -> list[str]:
    data = load_element_yaml(project_root, relative_path)
    patch_paths: list[str] = []
    raw_sources = data.get("sources") if isinstance(data, dict) else []
    if isinstance(raw_sources, dict):
        raw_sources = [raw_sources]
    for source in raw_sources or []:
        if not isinstance(source, dict):
            continue
        if source.get("kind") in ("patch", "patch_queue"):
            path = source.get("path")
            if isinstance(path, str):
                patch_paths.extend(_parse_patch_source(project_root, path))
    return [
        _copy_patch_file(project_root, output_dir, patch_path)
        for patch_path in patch_paths
    ]


def propagate_filter_sources(modules: dict[str, dict[str, Any]]) -> None:
    """Give source-less filter elements their wrapped element's source info."""

    def has_source(module: dict[str, Any]) -> bool:
        return bool(module.get("tar_url") or module.get("repo_url"))

    def resolve(name: str, stack: set[str]) -> dict[str, Any] | None:
        module = modules[name]
        if has_source(module):
            return module
        if module.get("kind") != "filter" or name in stack:
            return None
        next_stack = stack | {name}
        for key in ("build_depends", "depends"):
            for dep in module.get(key, []) or []:
                if not isinstance(dep, str):
                    continue
                target = dependency_to_module(dep, modules)
                if target is None or target == name or target in next_stack:
                    continue
                provider = resolve(target, next_stack)
                if provider is None:
                    continue
                for field in SOURCE_FIELDS:
                    module[field] = copy.deepcopy(provider.get(field))
                module["source_element"] = (
                    provider.get("source_element") or provider.get("element_path")
                )
                return module
        return None

    for name in sorted(modules):
        if modules[name].get("kind") == "filter" and not has_source(modules[name]):
            resolve(name, set())


def parse_manifest(
    project_root: Path,
    output_dir: Path,
    tag_resolver: Any,
) -> dict[str, dict[str, Any]]:
    aliases = load_aliases(project_root)
    base_variables = load_project_variables(project_root)
    element_paths: list[Path] = []
    for directory in ELEMENT_DIRS:
        element_dir = project_root / directory
        if not element_dir.is_dir():
            raise ResolutionError(f"manifest directory not found: {directory}")
        element_paths.extend(sorted(element_dir.glob("*.bst")))
    if not element_paths:
        raise ResolutionError("no BuildStream elements found in manifest")

    modules: dict[str, dict[str, Any]] = {}
    pending_tasks: list[dict[str, Any]] = []
    for path in element_paths:
        relative_path = path.relative_to(project_root).as_posix()
        name = path.stem
        if name in modules:
            raise ResolutionError(f"duplicate module name {name!r} in manifest")
        module, pending = parse_element(
            project_root, relative_path, aliases, base_variables
        )
        modules[name] = module
        if pending is not None:
            pending_tasks.append(pending)

    if pending_tasks and hasattr(tag_resolver, "prefetch_projects"):
        tag_resolver.prefetch_projects(
            sorted(
                {
                    task["project_path"]
                    for task in pending_tasks
                    if task.get("project_path")
                }
            )
        )

    for task in pending_tasks:
        module = modules[task["module"]]
        try:
            if task["kind"] == "version":
                resolved = tag_resolver.resolve_project_version(
                    task["project_path"], task["version"], task["context"]
                )
                expected = task.get("expected_commit")
                if expected:
                    actual = resolved["commit"]
                    if not (
                        actual == expected
                        or actual.startswith(expected)
                        or expected.startswith(actual)
                    ):
                        raise ResolutionError(
                            f"manifest ref commit {expected} for {task['module']} "
                            f"({task['context']}) does not match tag "
                            f"{resolved['tag']} commit {actual} in {task['project_path']}"
                        )
                module["tag"] = resolved["tag"]
                module["commit"] = resolved["commit"]
                if module["ref"] is None:
                    module["ref"] = resolved["tag"]
            elif task["kind"] == "repo_tag":
                resolved = tag_resolver.resolve_repo_tag(
                    task["repo_url"], task["tag"], task["context"]
                )
                module["tag"] = resolved["tag"]
                module["commit"] = resolved["commit"]
                if module["ref"] is None:
                    module["ref"] = resolved["tag"]
            else:
                resolved = tag_resolver.resolve_project_commit(
                    task["project_path"], task["expected_commit"], task["context"]
                )
                module["tag"] = resolved["tag"]
                module["commit"] = resolved["commit"]
                if module["ref"] is None:
                    module["ref"] = resolved["tag"]
                module["version"] = normalize_manifest_tag_version(resolved["tag"])
        except ResolutionError:
            raise
        except Exception as error:  # noqa: BLE001
            raise ResolutionError(
                f"failed to resolve tag for {task['module']} "
                f"({task['context']}): {error}"
            ) from error

    patches_dir = output_dir / "patches"
    if patches_dir.exists():
        shutil.rmtree(patches_dir)
    for relative_path in sorted(
        path.relative_to(project_root).as_posix() for path in element_paths
    ):
        module = modules[Path(relative_path).stem]
        module["patches"] = _copy_element_patches(
            project_root, relative_path, output_dir
        )

    propagate_filter_sources(modules)
    return modules


def load_manifest_junctions(
    project_root: Path,
    aliases: dict[str, str],
    base_variables: dict[str, str],
) -> dict[str, dict[str, Any]]:
    junctions: dict[str, dict[str, Any]] = {}
    for name, relative_path in (
        ("freedesktop-sdk", "elements/freedesktop-sdk.bst"),
        ("freedesktop-sdk-extra", "elements/freedesktop-sdk-extra.bst"),
    ):
        if not (project_root / relative_path).is_file():
            continue
        data = load_element_yaml(project_root, relative_path)
        if not isinstance(data, dict):
            continue
        for source in data.get("sources") or []:
            if not isinstance(source, dict) or source.get("kind") not in ("git_repo", "git"):
                continue
            raw_url = source.get("url")
            if not isinstance(raw_url, str):
                continue
            repo_url = expand_source_url(raw_url, aliases, base_variables)
            raw_ref = str(source.get("ref", ""))
            tag, commit = parse_git_ref(raw_ref)
            if commit is None:
                raise ResolutionError(
                    f"cannot parse junction ref {raw_ref!r} in {relative_path}"
                )
            junctions[name] = {
                "element_path": relative_path,
                "repo_url": repo_url,
                "tag": tag,
                "commit": commit,
                "ref": raw_ref,
            }
            break
    return junctions


def _finish_external_pin(
    module: dict[str, Any],
    module_name: str,
    origin: str,
    source_element_label: str,
    project_root: Path,
    relative_path: str,
    output_dir: Path,
) -> dict[str, Any]:
    module["name"] = module_name
    module["origin"] = origin
    module["element_path"] = source_element_label
    module["source_element"] = source_element_label
    canonical_repo = FALLBACK_UPSTREAM_REPOS.get(module_name)
    if canonical_repo:
        module["repo_url"] = canonical_repo
    tag = module.get("tag")
    if isinstance(tag, str) and tag:
        module["version"] = normalize_tag_version(tag, module_name)
    module["snaps"] = []
    module["patches"] = _copy_element_patches(project_root, relative_path, output_dir)
    return module


def load_external_pins(
    project_root: Path,
    output_dir: Path,
    cache_dir: Path | None,
    aliases: dict[str, str],
    base_variables: dict[str, str],
) -> dict[str, dict[str, Any]]:
    """Resolve external module pins from manifest junctions and gnomeos-deps."""
    pins: dict[str, dict[str, Any]] = {}
    for relative_path, module_name in MANIFEST_GNOMEOS_PIN_ELEMENTS.items():
        if not (project_root / relative_path).is_file():
            continue
        module, _pending = parse_element(
            project_root, relative_path, aliases, base_variables
        )
        pins[module_name] = _finish_external_pin(
            module,
            module_name,
            "gnome-build-meta",
            relative_path,
            project_root,
            relative_path,
            output_dir,
        )

    junctions = load_manifest_junctions(project_root, aliases, base_variables)
    for junction_name, element_map in EXTERNAL_PIN_ELEMENTS.items():
        junction = junctions.get(junction_name)
        if junction is None:
            continue
        if cache_dir is None:
            raise ResolutionError(
                f"cache directory required to fetch {junction_name} pins"
            )
        paths = list(element_map) + EXTERNAL_PIN_EXTRA_PATHS.get(junction_name, [])
        checkout = ensure_git_checkout(
            cache_dir,
            junction_name,
            junction["repo_url"],
            junction["commit"],
            paths,
        )
        for relative_path, module_name in element_map.items():
            if not (checkout / relative_path).is_file():
                raise ResolutionError(
                    f"pinned element {relative_path} missing from {junction_name}"
                )
            module, _pending = parse_element(
                checkout, relative_path, aliases, base_variables
            )
            label = f"{junction_name}.bst:{relative_path}"
            pins[module_name] = _finish_external_pin(
                module,
                module_name,
                junction_name,
                label,
                checkout,
                relative_path,
                output_dir,
            )
    return pins


def map_package_to_module(package: str, known_modules: set[str]) -> str | None:
    if package in PACKAGE_MODULE_MAP:
        mapped = PACKAGE_MODULE_MAP[package]
        if mapped is None:
            return None
        return MODULE_ALIASES.get(mapped, mapped)
    if package in MODULE_ALIASES:
        return MODULE_ALIASES[package]
    if package in known_modules:
        return package
    return None


def _read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def _extract_apt_download_packages(text: str) -> list[str]:
    packages: list[str] = []
    for match in re.finditer(r"apt-get\s+download\s+([^\n;&|]+)", text):
        for token in match.group(1).split():
            token = token.strip("'\"")
            if token and not token.startswith("-"):
                packages.append(token)
    for match in re.finditer(r"dpkg-deb\s+-x\s+([A-Za-z0-9+.-]+)_", text):
        packages.append(match.group(1))
    return packages


def _module_matches_in_url(url: str, module_names: Iterable[str]) -> list[str]:
    matches: list[str] = []
    for module in sorted(set(module_names), key=len, reverse=True):
        pattern = r"(?:^|[/_.-])" + re.escape(module) + r"(?:$|[/_.-])"
        if re.search(pattern, url):
            matches.append(module)
    return matches


def discover_snap_modules(
    local_sources_dir: Path,
    manifest_module_names: Iterable[str],
    required_snaps: Iterable[str] = REQUIRED_SNAPS,
) -> tuple[dict[str, list[str]], dict[str, list[str]], list[dict[str, Any]]]:
    """Inspect local-sources snap recipes for the modules they need."""
    manifest_modules = set(manifest_module_names)
    known_modules = manifest_modules | set(FALLBACK_MODULES)
    module_snaps: dict[str, set[str]] = {}
    fallback_needs: dict[str, set[str]] = {}
    unresolved: list[dict[str, Any]] = []

    for snap in required_snaps:
        snap_dir = local_sources_dir / snap
        if not snap_dir.is_dir():
            unresolved.append(
                {
                    "snap": snap,
                    "module": None,
                    "reason": f"local-sources/{snap} not found",
                }
            )
            continue
        candidates: set[str] = set()
        snapcraft_path = snap_dir / "snap" / "snapcraft.yaml"
        recipe_text = ""
        recipe: Any = {}
        if snapcraft_path.is_file():
            recipe_text = _read_text(snapcraft_path)
            try:
                recipe = yaml.safe_load(recipe_text) or {}
            except yaml.YAMLError as error:
                unresolved.append(
                    {
                        "snap": snap,
                        "module": None,
                        "reason": f"cannot parse {snapcraft_path}: {error}",
                    }
                )
                continue
        parts = recipe.get("parts") if isinstance(recipe, dict) else {}
        source_urls: list[str] = []
        packages: list[str] = []
        if isinstance(parts, dict):
            for part_name, part in parts.items():
                if isinstance(part_name, str):
                    mapped_part = map_package_to_module(part_name, known_modules)
                    if mapped_part:
                        candidates.add(mapped_part)
                if not isinstance(part, dict):
                    continue
                for package in _as_list(part.get("stage-packages")):
                    if isinstance(package, str):
                        packages.append(package)
                source = part.get("source")
                if isinstance(source, str) and source.startswith(("http://", "https://", "git@")):
                    source_urls.append(source)
                build = part.get("override-build")
                if isinstance(build, str):
                    packages.extend(_extract_apt_download_packages(build))
        packages.extend(_extract_apt_download_packages(recipe_text))

        # Scan README and shell scripts for source URLs and apt download
        # commands too (for example provd's build script).
        for path in sorted(snap_dir.glob("*.sh")):
            text = _read_text(path)
            packages.extend(_extract_apt_download_packages(text))
            for match in re.finditer(r"https?://[^\s'\"`)]+", text):
                source_urls.append(match.group(0))
        readme = snap_dir / "README.md"
        if readme.is_file():
            for match in re.finditer(r"https?://[^\s'\"`)]+", _read_text(readme)):
                source_urls.append(match.group(0))

        unresolved_packages: set[str] = set()
        for package in packages:
            mapped = map_package_to_module(package, known_modules)
            if mapped:
                candidates.add(mapped)
            elif package.startswith(("gnome-", "libgnome")):
                unresolved_packages.add(package)
        for url in source_urls:
            for matched in _module_matches_in_url(url, known_modules):
                candidates.add(matched)

        # Snap directory names such as pipewire-snap/provd-snap identify
        # their primary module too.
        if snap.endswith("-snap"):
            base = snap[: -len("-snap")]
            mapped = map_package_to_module(base, known_modules)
            if mapped:
                candidates.add(mapped)
        for explicit in SNAP_EXPLICIT_MODULES.get(snap, ()):
            if explicit in known_modules:
                candidates.add(explicit)

        # Pull in known fallback dependencies (for example gnome-keyring ->
        # gcr3, speech-dispatcher -> espeak-ng) so their snaps list is right.
        expanded = set(candidates)
        stack = list(candidates)
        while stack:
            raw_candidate = stack.pop()
            current = MODULE_ALIASES.get(raw_candidate, raw_candidate)
            for dep in FALLBACK_MODULE_DEPENDS.get(current, []):
                if dep not in expanded:
                    expanded.add(dep)
                    stack.append(dep)
        candidates = expanded

        for package in sorted(unresolved_packages):
            unresolved.append(
                {
                    "snap": snap,
                    "module": package,
                    "reason": (
                        "GNOME package staged by snap recipe has no "
                        "gnome-build-meta element or verified upstream "
                        "repository mapping"
                    ),
                }
            )

        for candidate in sorted(candidates):
            module = MODULE_ALIASES.get(candidate, candidate)
            if module in manifest_modules:
                module_snaps.setdefault(module, set()).add(snap)
            elif module in FALLBACK_MODULES:
                module_snaps.setdefault(module, set()).add(snap)
                fallback_needs.setdefault(module, set()).add(snap)
            else:
                unresolved.append(
                    {
                        "snap": snap,
                        "module": candidate,
                        "reason": "no manifest element or verified upstream repository mapping",
                    }
                )

    module_snap_list = {
        module: sorted(snaps) for module, snaps in module_snaps.items()
    }
    fallback_list = {
        module: sorted(snaps) for module, snaps in fallback_needs.items()
    }
    return module_snap_list, fallback_list, unresolved


def _parse_shell_default(text: str, variable: str) -> str | None:
    match = re.search(
        rf'^{re.escape(variable)}="\$\{{[A-Za-z0-9_]+:-([^}}]*)\}}"',
        text,
        re.MULTILINE,
    )
    if match:
        return match.group(1)
    match = re.search(rf'^{re.escape(variable)}="([^"]*)"', text, re.MULTILINE)
    return match.group(1) if match else None


def resolve_provd(
    local_sources_dir: Path,
    tag_resolver: Any,
) -> dict[str, Any]:
    script = local_sources_dir / "provd-snap" / "build-provd-from-source.sh"
    if not script.is_file():
        raise ResolutionError(
            "local-sources/provd-snap/build-provd-from-source.sh not found"
        )
    text = _read_text(script)
    repo_url = _parse_shell_default(text, "REPO")
    ref = _parse_shell_default(text, "REF")
    commit_default = _parse_shell_default(text, "COMMIT")
    if not repo_url:
        raise ResolutionError(f"cannot find REPO default in {script}")
    if not ref and not commit_default:
        raise ResolutionError(f"cannot find REF or COMMIT default in {script}")

    tag = None
    version = None
    if commit_default:
        commit = commit_default
    else:
        resolved = tag_resolver.resolve_repo_ref(repo_url, ref or "")
        commit = resolved["commit"]
        if resolved.get("tag"):
            tag = resolved["tag"]
            version = normalize_manifest_tag_version(tag)
    return {
        "repo_url": repo_url,
        "tag": tag,
        "commit": commit,
        "ref": ref or commit_default,
        "version": version,
    }


def project_path_from_repo_url(repo_url: str) -> str:
    parsed = urllib.parse.urlparse(repo_url)
    path = parsed.path.lstrip("/")
    if path.endswith(".git"):
        path = path[:-4]
    return path


def _ensure_known_fallback_depends(entry: dict[str, Any], module_name: str) -> None:
    depends = list(entry.get("depends") or [])
    for dep in FALLBACK_MODULE_DEPENDS.get(module_name, []):
        if not any(
            existing == dep or dependency_to_module(existing, {dep: {}}) == dep
            for existing in depends
        ):
            depends.append(dep)
    entry["depends"] = depends


def resolve_fallback_modules(
    fallback_needs: dict[str, list[str]],
    local_sources_dir: Path,
    tag_resolver: Any,
    external_pins: dict[str, dict[str, Any]] | None = None,
) -> tuple[dict[str, dict[str, Any]], list[dict[str, Any]]]:
    modules: dict[str, dict[str, Any]] = {}
    unresolved: list[dict[str, Any]] = []
    external_pins = external_pins or {}
    for module_name in sorted(fallback_needs):
        snaps = sorted(fallback_needs[module_name])
        try:
            if module_name in external_pins:
                entry = copy.deepcopy(external_pins[module_name])
                entry.setdefault("name", module_name)
                entry.setdefault("origin", "gnome-build-meta")
                entry.setdefault("kind", None)
                entry.setdefault("element_path", None)
                entry.setdefault("source_element", None)
                entry.setdefault("version", None)
                entry.setdefault("repo_url", None)
                entry.setdefault("tag", None)
                entry.setdefault("commit", None)
                entry.setdefault("ref", None)
                entry.setdefault("tar_url", None)
                entry.setdefault("tar_sha256", None)
                entry.setdefault("subprojects", [])
                entry.setdefault("meson_options", [])
                entry.setdefault("patches", [])
                entry.setdefault("depends", [])
                entry.setdefault("build_depends", [])
                entry.setdefault("runtime_depends", [])
                entry["snaps"] = snaps
                _ensure_known_fallback_depends(entry, module_name)
                modules[module_name] = entry
                continue

            if module_name == "provd":
                resolved = resolve_provd(local_sources_dir, tag_resolver)
                origin = "local-sources"
                element_path = None
                source_element = None
                kind = None
                tar_url = None
                tar_sha256 = None
                subprojects: list[Any] = []
                meson_options: list[str] = []
                patches: list[str] = []
                build_depends: list[str] = []
                runtime_depends: list[str] = []
            elif module_name in PINNED_UPSTREAM_VERSIONS:
                version = PINNED_UPSTREAM_VERSIONS[module_name]
                repo_url = FALLBACK_UPSTREAM_REPOS.get(module_name)
                if not repo_url:
                    raise ResolutionError(
                        f"no verified upstream repository mapping for {module_name}"
                    )
                project_path = project_path_from_repo_url(repo_url)
                selected = tag_resolver.resolve_project_version(
                    project_path, version, f"local-sources:{module_name}"
                )
                resolved = {
                    "repo_url": repo_url,
                    "tag": selected["tag"],
                    "commit": selected["commit"],
                    "ref": selected["tag"],
                    "version": normalize_tag_version(selected["tag"], module_name),
                }
                origin = "local-sources"
                element_path = None
                source_element = None
                kind = None
                tar_url = None
                tar_sha256 = None
                subprojects = []
                meson_options = []
                patches = []
                build_depends = []
                runtime_depends = []
            else:
                repo_url = FALLBACK_UPSTREAM_REPOS.get(module_name)
                if not repo_url:
                    raise ResolutionError(
                        f"no verified upstream repository mapping for {module_name}"
                    )
                selected = tag_resolver.latest_stable_repo_tag(repo_url)
                resolved = {
                    "repo_url": repo_url,
                    "tag": selected["tag"],
                    "commit": selected["commit"],
                    "ref": selected["tag"],
                    "version": selected["version"],
                }
                origin = "local-sources"
                element_path = None
                source_element = None
                kind = None
                tar_url = None
                tar_sha256 = None
                subprojects = []
                meson_options = []
                patches = []
                build_depends = []
                runtime_depends = []
            entry = {
                "name": module_name,
                "origin": origin,
                "kind": kind,
                "element_path": element_path,
                "source_element": source_element,
                "version": resolved["version"],
                "repo_url": resolved["repo_url"],
                "tag": resolved["tag"],
                "commit": resolved["commit"],
                "ref": resolved["ref"],
                "tar_url": tar_url,
                "tar_sha256": tar_sha256,
                "subprojects": subprojects,
                "meson_options": meson_options,
                "patches": patches,
                "depends": [],
                "build_depends": build_depends,
                "runtime_depends": runtime_depends,
                "snaps": snaps,
            }
            _ensure_known_fallback_depends(entry, module_name)
            modules[module_name] = entry
        except ResolutionError as error:
            unresolved.append(
                {
                    "snap": ", ".join(snaps),
                    "module": module_name,
                    "reason": str(error),
                }
            )
        except Exception as error:  # noqa: BLE001
            unresolved.append(
                {
                    "snap": ", ".join(snaps),
                    "module": module_name,
                    "reason": f"unexpected error: {error}",
                }
            )
    return modules, unresolved


def dependency_to_module(dep: str, modules: dict[str, Any]) -> str | None:
    if dep in modules:
        return dep
    tail = dep.split(":", 1)[1] if ":" in dep else dep
    tail = tail.rsplit("/", 1)[-1]
    if tail.endswith(".bst"):
        tail = tail[:-4]
    if tail in modules:
        return tail
    return None


def compute_build_order(modules: dict[str, dict[str, Any]]) -> list[str]:
    names = sorted(modules)
    indegree = {name: 0 for name in names}
    dependents: dict[str, set[str]] = {name: set() for name in names}
    edges: set[tuple[str, str]] = set()
    for name in names:
        module = modules[name]
        for key in ("depends", "build_depends"):
            for dep in module.get(key, []) or []:
                if not isinstance(dep, str):
                    continue
                target = dependency_to_module(dep, modules)
                if target is None or target == name:
                    continue
                edges.add((target, name))
    for target, name in edges:
        indegree[name] += 1
        dependents[target].add(name)
    ready = [name for name in names if indegree[name] == 0]
    heapq.heapify(ready)
    order: list[str] = []
    while ready:
        name = heapq.heappop(ready)
        order.append(name)
        for dependent in sorted(dependents[name]):
            indegree[dependent] -= 1
            if indegree[dependent] == 0:
                heapq.heappush(ready, dependent)
    if len(order) != len(names):
        remaining = sorted(set(names) - set(order))
        raise ResolutionError(
            "dependency cycle in manifest modules: " + ", ".join(remaining)
        )
    return order


def build_lockfile(
    project_root: Path,
    output_dir: Path,
    manifest: dict[str, Any],
    target: str,
    tag_resolver: Any,
    local_sources_dir: Path,
    required_snaps: Iterable[str] = REQUIRED_SNAPS,
    cache_dir: Path | None = None,
    external_pins: dict[str, dict[str, Any]] | None = None,
) -> dict[str, Any]:
    output_dir.mkdir(parents=True, exist_ok=True)
    modules = parse_manifest(project_root, output_dir, tag_resolver)
    if external_pins is None:
        aliases = load_aliases(project_root)
        base_variables = load_project_variables(project_root)
        external_pins = load_external_pins(
            project_root,
            output_dir,
            cache_dir,
            aliases,
            base_variables,
        )
    module_snaps, fallback_needs, unresolved = discover_snap_modules(
        local_sources_dir, modules.keys(), required_snaps
    )
    fallback_modules, fallback_unresolved = resolve_fallback_modules(
        fallback_needs,
        local_sources_dir,
        tag_resolver,
        external_pins=external_pins,
    )
    unresolved.extend(fallback_unresolved)
    for name, module in modules.items():
        module["snaps"] = module_snaps.get(name, [])
    for name, module in fallback_modules.items():
        if name in modules:
            # Manifest modules are authoritative over fallback pins.
            modules[name]["snaps"] = sorted(
                set(modules[name].get("snaps", [])) | set(module.get("snaps", []))
            )
        else:
            modules[name] = module
    ordered_modules = {name: modules[name] for name in sorted(modules)}
    unresolved.sort(key=lambda item: (str(item.get("snap")), str(item.get("module")), str(item.get("reason"))))
    lockfile = {
        "schema_version": 1,
        "target": target,
        "manifest": {
            "project": MANIFEST_PROJECT,
            "tag": manifest["tag"],
            "commit": manifest["commit"],
            "tarball_url": manifest_tarball_url(manifest["tag"]),
        },
        "modules": ordered_modules,
        "build_order": compute_build_order(ordered_modules),
        "unresolved": unresolved,
    }
    return lockfile


def write_lockfile(lockfile: dict[str, Any], output_dir: Path) -> Path:
    destination = output_dir / "gnome-build-meta.lock.json"
    temporary = destination.with_name(destination.name + ".tmp")
    with temporary.open("w", encoding="utf-8") as handle:
        json.dump(lockfile, handle, indent=2, sort_keys=True, ensure_ascii=False)
        handle.write("\n")
    os.replace(temporary, destination)
    return destination


def _default_cache_dir() -> Path:
    base = os.environ.get("XDG_CACHE_HOME")
    if base:
        return Path(base) / "gnome-upstream-resolve"
    return Path.home() / ".cache" / "gnome-upstream-resolve"


def run_resolver(
    target: str,
    output_dir: Path,
    cache_dir: Path | None = None,
    local_sources_dir: Path | None = None,
    tag_resolver: Any | None = None,
) -> dict[str, Any]:
    config = parse_target(target)
    cache_root = (cache_dir or _default_cache_dir()).expanduser()
    cache_root.mkdir(parents=True, exist_ok=True)
    output_dir = output_dir.expanduser()
    output_dir.mkdir(parents=True, exist_ok=True)
    if local_sources_dir is None:
        local_sources_dir = Path(__file__).resolve().parent.parent / "local-sources"
    resolver = tag_resolver or GnomeTagResolver()

    if hasattr(resolver, "manifest_tags"):
        manifest_tags = resolver.manifest_tags()
    else:
        manifest_tags = resolver.client.project_tags(MANIFEST_PROJECT)
    latest = select_latest_stable_tag(manifest_tags, config.tag_pattern)
    tag = latest["name"]
    commit = latest["commit"]["id"]
    project_root = ensure_manifest_extracted(cache_root, tag)
    manifest = {"tag": tag, "commit": commit}
    lockfile = build_lockfile(
        project_root=project_root,
        output_dir=output_dir,
        manifest=manifest,
        target=config.name,
        tag_resolver=resolver,
        local_sources_dir=local_sources_dir,
        cache_dir=cache_root,
    )
    write_lockfile(lockfile, output_dir)
    return lockfile


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Resolve GNOME upstream modules using gnome-build-meta."
    )
    parser.add_argument(
        "--target",
        required=True,
        help="upstream channel target (only 'stable' is implemented)",
    )
    parser.add_argument(
        "--output-dir",
        required=True,
        type=Path,
        help="directory to write gnome-build-meta.lock.json and patches/",
    )
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=None,
        help="cache directory for the gnome-build-meta tarball/extraction",
    )
    parser.add_argument(
        "--local-sources",
        type=Path,
        default=None,
        help="local-sources directory (default: repository local-sources/)",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        lockfile = run_resolver(
            target=args.target,
            output_dir=args.output_dir,
            cache_dir=args.cache_dir,
            local_sources_dir=args.local_sources,
        )
    except ResolutionError as error:
        print(f"gnome-upstream-resolve: error: {error}", file=sys.stderr)
        return 1
    manifest = lockfile["manifest"]
    modules = lockfile["modules"]
    print(
        f"Resolved gnome-build-meta {manifest['tag']} "
        f"({manifest['commit']}) -> {args.output_dir / 'gnome-build-meta.lock.json'}"
    )
    print(
        f"Modules: {len(modules)}; build order entries: {len(lockfile['build_order'])}; "
        f"unresolved: {len(lockfile['unresolved'])}"
    )
    for item in lockfile["unresolved"]:
        print(
            "gnome-upstream-resolve: unresolved: "
            f"snap={item.get('snap')} module={item.get('module')}: {item.get('reason')}",
            file=sys.stderr,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
