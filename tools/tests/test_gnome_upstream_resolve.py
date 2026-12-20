import importlib.util
import json
import sys
from pathlib import Path

import pytest


TESTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = TESTS_DIR.parent.parent
SCRIPT_PATH = REPO_ROOT / "tools" / "gnome-upstream-resolve.py"
FIXTURE_MANIFEST = TESTS_DIR / "fixtures" / "gnome-build-meta"
FIXTURE_LOCAL_SOURCES = TESTS_DIR / "fixtures" / "local-sources"


def load_resolver():
    spec = importlib.util.spec_from_file_location("gnome_upstream_resolve", SCRIPT_PATH)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


resolver = load_resolver()


class FakeTagResolver:
    def __init__(self, tags_by_project=None, repo_tags=None, refs=None, manifest_tags=None):
        self.tags_by_project = tags_by_project or {}
        self.repo_tags = repo_tags or {}
        self.refs = refs or {}
        self._manifest_tags = manifest_tags or []

    def manifest_tags(self):
        return self._manifest_tags

    def prefetch_projects(self, project_paths):
        return None

    def resolve_project_version(self, project_path, version, context=""):
        if project_path not in self.tags_by_project:
            raise resolver.ResolutionError(
                f"fixture has no tags for {project_path} ({context})"
            )
        return resolver.match_project_version(
            self.tags_by_project[project_path], project_path, version, context
        )

    def resolve_project_commit(self, project_path, commit, context=""):
        if project_path not in self.tags_by_project:
            raise resolver.ResolutionError(
                f"fixture has no tags for {project_path} ({context})"
            )
        return resolver.match_project_commit(
            self.tags_by_project[project_path], project_path, commit, context
        )

    def latest_stable_repo_tag(self, repo_url):
        if repo_url not in self.repo_tags:
            raise resolver.ResolutionError(f"fixture has no tags for {repo_url}")
        return resolver.select_first_stable_repo_tag(self.repo_tags[repo_url], repo_url)

    def resolve_repo_tag(self, repo_url, tag, context=""):
        for name, commit in self.repo_tags.get(repo_url, []):
            if name == tag:
                return {"tag": name, "commit": commit}
        raise resolver.ResolutionError(
            f"fixture cannot resolve tag {tag!r} in {repo_url} ({context})"
        )

    def resolve_repo_ref(self, repo_url, ref):
        key = (repo_url, ref)
        if key not in self.refs:
            raise resolver.ResolutionError(f"fixture cannot resolve {ref} in {repo_url}")
        return self.refs[key]


def fake_tag_resolver(**overrides):
    sha = lambda char: char * 40
    tags_by_project = {
        "GNOME/demo": [("51.2", sha("a"))],
        "GNOME/lib": [("1.0", sha("c"))],
        "GNOME/app": [("51.2", sha("d"))],
        "GNOME/helper": [("v2.3.4", sha("b"))],
        "GNOME/gnome-session": [("51.0", sha("1"))],
        "GNOME/at-spi2-core": [("2.62.2", sha("2"))],
        "GNOME/orca": [("51.2", sha("3"))],
        "GNOME/gjs": [("1.90.2", sha("4"))],
        "GNOME/gvfs": [("1.62.0", sha("9"))],
        "GNOME/gcr": [("4.4.1", sha("f")), ("3.41.2", sha("e"))],
    }
    # GitLab API order is updated/commit date descending: latest first.
    repo_tags = {
        "https://gitlab.freedesktop.org/pipewire/pipewire.git": [
            ("1.6.12", sha("b")),
            ("1.6.2", sha("a")),
            ("2.0-rc1", sha("c")),
        ],
        "https://gitlab.freedesktop.org/pipewire/wireplumber.git": [
            ("0.5.21", sha("d")),
        ],
        "https://gitlab.freedesktop.org/accountsservice/accountsservice.git": [
            ("26.27.3", sha("e")),
        ],
        "https://gitlab.freedesktop.org/geoclue/geoclue.git": [
            ("2.8.2", sha("f")),
        ],
        "https://github.com/brailcom/speechd.git": [
            ("0.12.1", sha("1")),
        ],
        "https://github.com/espeak-ng/espeak-ng.git": [
            ("1.52.0", sha("a")),
        ],
        "https://gitlab.freedesktop.org/xkeyboard-config/xkeyboard-config.git": [
            ("2.49", sha("b")),
        ],
        "https://gitlab.freedesktop.org/libfprint/fprintd.git": [
            ("v1.94.5", sha("2")),
        ],
        "https://gitlab.freedesktop.org/libfprint/libfprint.git": [
            ("v1.94.100", sha("4")),
            ("v1.94.10", sha("3")),
        ],
        "https://github.com/alsa-project/alsa-ucm-conf.git": [
            ("v1.2.16.1", sha("5")),
        ],
        "https://gitlab.gnome.org/GNOME/gnome-terminal.git": [
            ("3.60.0", sha("6")),
            ("3.97.0", sha("7")),
        ],
        "https://gitlab.gnome.org/GNOME/gnome-keyring.git": [
            ("51.1", sha("8")),
            ("51.0", sha("9")),
        ],
        "https://gitlab.gnome.org/GNOME/libgnomekbd.git": [
            ("3.28.1", sha("a")),
        ],
        "https://gitlab.gnome.org/GNOME/libwnck.git": [
            ("43.3", sha("b")),
        ],
        "https://github.com/ibus/ibus.git": [
            ("1.5.35-beta1", sha("8")),
        ],
    }
    refs = {
        (
            "https://github.com/example/ubuntu-desktop-provision",
            "core26-provd",
        ): {
            "commit": sha("7"),
            "tag": "",
            "ref": "core26-provd",
        }
    }
    tags_by_project.update(overrides.pop("tags_by_project", {}))
    repo_tags.update(overrides.pop("repo_tags", {}))
    refs.update(overrides.pop("refs", {}))
    return FakeTagResolver(
        tags_by_project=tags_by_project,
        repo_tags=repo_tags,
        refs=refs,
        manifest_tags=overrides.pop("manifest_tags", []),
    )


def fake_external_pin(
    name,
    origin,
    source_element,
    version,
    tag,
    commit_char,
    repo_url,
    depends=None,
):
    return {
        "name": name,
        "origin": origin,
        "kind": "meson",
        "element_path": source_element,
        "source_element": source_element,
        "version": version,
        "repo_url": repo_url,
        "tag": tag,
        "commit": commit_char * 40,
        "ref": tag,
        "tar_url": None,
        "tar_sha256": None,
        "subprojects": [],
        "meson_options": [],
        "patches": [],
        "depends": depends or [],
        "build_depends": [],
        "runtime_depends": [],
        "snaps": [],
    }


def fake_external_pins():
    return {
        "pipewire": fake_external_pin(
            "pipewire",
            "freedesktop-sdk",
            "freedesktop-sdk.bst:elements/components/_private/pipewire-base.bst",
            "1.6.11",
            "1.6.11",
            "A",
            "https://gitlab.freedesktop.org/pipewire/pipewire.git",
        ),
        "wireplumber": fake_external_pin(
            "wireplumber",
            "freedesktop-sdk",
            "freedesktop-sdk.bst:elements/components/wireplumber.bst",
            "0.5.19",
            "0.5.19",
            "B",
            "https://gitlab.freedesktop.org/pipewire/wireplumber.git",
            depends=["components/pipewire.bst"],
        ),
        "geoclue": fake_external_pin(
            "geoclue",
            "freedesktop-sdk",
            "freedesktop-sdk.bst:elements/components/_private/geoclue-base.bst",
            "2.8.2",
            "2.8.2",
            "C",
            "https://gitlab.freedesktop.org/geoclue/geoclue.git",
        ),
        "accountsservice": fake_external_pin(
            "accountsservice",
            "freedesktop-sdk-extra",
            "freedesktop-sdk-extra.bst:elements/components/accountsservice.bst",
            "26.27.3",
            "26.27.3",
            "D",
            "https://gitlab.freedesktop.org/accountsservice/accountsservice.git",
        ),
        "speech-dispatcher": fake_external_pin(
            "speech-dispatcher",
            "freedesktop-sdk-extra",
            "freedesktop-sdk-extra.bst:elements/components/speech-dispatcher.bst",
            "0.12.1",
            "0.12.1",
            "E",
            "https://github.com/brailcom/speechd.git",
            depends=["components/espeak-ng.bst"],
        ),
        "espeak-ng": fake_external_pin(
            "espeak-ng",
            "freedesktop-sdk-extra",
            "freedesktop-sdk-extra.bst:elements/components/espeak-ng.bst",
            "1.52.0",
            "1.52.0",
            "F",
            "https://github.com/espeak-ng/espeak-ng.git",
        ),
        "xkeyboard-config": fake_external_pin(
            "xkeyboard-config",
            "freedesktop-sdk",
            "freedesktop-sdk.bst:elements/components/xorg-data-xkeyboard-config.bst",
            "2.49",
            "xkeyboard-config-2.49",
            "2",
            "https://gitlab.freedesktop.org/xkeyboard-config/xkeyboard-config.git",
        ),
        "wayland": fake_external_pin(
            "wayland",
            "freedesktop-sdk",
            "freedesktop-sdk.bst:elements/components/wayland.bst",
            "1.26.0",
            "1.26.0",
            "3",
            "https://gitlab.freedesktop.org/wayland/wayland.git",
        ),
        "wayland-protocols": fake_external_pin(
            "wayland-protocols",
            "freedesktop-sdk",
            "freedesktop-sdk.bst:elements/components/wayland-protocols.bst",
            "1.50",
            "1.50",
            "4",
            "https://gitlab.freedesktop.org/wayland/wayland-protocols.git",
        ),
    }


def test_parse_target_only_stable_is_implemented():
    assert resolver.parse_target("stable").name == "stable"
    with pytest.raises(resolver.ResolutionError, match="not implemented yet"):
        resolver.parse_target("beta")
    with pytest.raises(resolver.ResolutionError, match="not implemented yet"):
        resolver.parse_target("edge")
    with pytest.raises(resolver.ResolutionError, match="unknown target"):
        resolver.parse_target("nightly")


def test_select_latest_stable_tag_uses_numeric_version_not_timestamp():
    tags = [
        {
            "name": "50.7",
            "commit": {"id": "0" * 40, "committed_date": "2026-12-08T02:42:58+00:00"},
        },
        {
            "name": "51.2",
            "commit": {"id": "f" * 40, "committed_date": "2026-12-07T23:54:01+00:00"},
        },
        {
            "name": "51.1",
            "commit": {"id": "1" * 40, "committed_date": "2026-10-18T00:12:53+03:00"},
        },
        {
            "name": "50.6",
            "commit": {"id": "2" * 40, "committed_date": "2026-10-17T14:12:58+03:00"},
        },
    ]
    selected = resolver.select_latest_stable_tag(tags)
    assert selected["name"] == "51.2"
    assert selected["commit"]["id"] == "f" * 40


def test_select_latest_stable_tag_filters_prereleases_and_handles_patch_versions():
    tags = [
        {"name": "52.alpha", "commit": {"id": "a" * 40}},
        {"name": "52.beta", "commit": {"id": "b" * 40}},
        {"name": "52.rc", "commit": {"id": "c" * 40}},
        {"name": "52.0-rc1", "commit": {"id": "d" * 40}},
        {"name": "51.3", "commit": {"id": "e" * 40}},
        {"name": "51.3.1", "commit": {"id": "f" * 40}},
        {"name": "49-branchpoint", "commit": {"id": "0" * 40}},
    ]
    selected = resolver.select_latest_stable_tag(tags)
    assert selected["name"] == "51.3.1"

    # Two-component and three-component numeric tags are accepted.
    assert resolver.select_latest_stable_tag(
        [
            {"name": "51.2", "commit": {"id": "a" * 40}},
            {"name": "51.2.1", "commit": {"id": "b" * 40}},
        ]
    )["name"] == "51.2.1"

    with pytest.raises(resolver.ResolutionError, match="no stable numeric"):
        resolver.select_latest_stable_tag(
            [{"name": "51.rc", "commit": {"id": "a" * 40}}]
        )


def test_gitlab_client_paginates_with_next_page_header():
    pages = {
        1: ([{"name": "50.7"}], {"X-Next-Page": "2"}),
        2: ([{"name": "51.2"}], {"X-Next-Page": ""}),
    }

    class FakeClient(resolver.GitLabClient):
        def _get_json(self, url):
            assert "per_page=100" in url
            page = 1 if "&page=1" in url else 2
            data, headers = pages[page]
            return data, headers

    client = FakeClient(api_base="https://example.invalid/api/v4")
    tags = client.get_paginated("/projects/GNOME%2Fgnome-build-meta/repository/tags")
    assert [tag["name"] for tag in tags] == ["50.7", "51.2"]
    assert resolver.select_latest_stable_tag(tags)["name"] == "51.2"


def test_include_resolution_and_variable_substitution():
    aliases = resolver.load_aliases(FIXTURE_MANIFEST)
    base_vars = resolver.load_project_variables(FIXTURE_MANIFEST)
    module, pending = resolver.parse_element(
        FIXTURE_MANIFEST,
        "elements/sdk/demo.bst",
        aliases,
        base_vars,
    )
    assert module["element_path"] == "elements/sdk/demo.bst"
    assert module["version"] == "51.2"
    assert (
        module["tar_url"]
        == "https://download.gnome.org/sources/demo/51/demo-51.2.tar.xz"
    )
    assert module["tar_sha256"] == "a" * 64
    assert module["repo_url"] == "https://gitlab.gnome.org/GNOME/demo.git"
    assert module["meson_options"] == ["-Ddemo=disabled", "-Dbranch=51"]
    assert "sdk/helper.bst" in module["depends"]
    assert "core-deps/lib.bst" in module["depends"]
    assert "buildsystems/meson.bst" in module["build_depends"]
    # The include-file mapping is not a module dependency.
    assert not any(
        isinstance(dep, dict) or dep.startswith("freedesktop-sdk.bst:components/gcc")
        for dep in module["build_depends"]
    )
    assert pending["project_path"] == "GNOME/demo"
    assert pending["version"] == "51.2"


def test_tag_normalization_and_exact_version_matching():
    assert resolver.normalize_tag_version("v1.6", "pipewire") == "1.6"
    assert resolver.normalize_tag_version("grilo-0.3.19", "grilo") == "0.3.19"
    assert (
        resolver.normalize_tag_version("gupnp-av-0.14.5", "gupnp-av") == "0.14.5"
    )
    assert resolver.normalize_tag_version("LIBGSF_1_14_61", "libgsf") == "1.14.61"

    tags = [("v51.2", "a" * 40), ("51.2", "b" * 40), ("v51.1", "c" * 40)]
    assert resolver.match_project_version(tags, "GNOME/gnome-shell", "51.2") == {
        "tag": "51.2",
        "commit": "b" * 40,
    }
    assert resolver.match_project_version(
        [("v51.2", "a" * 40)], "GNOME/gnome-shell", "51.2"
    ) == {"tag": "v51.2", "commit": "a" * 40}
    with pytest.raises(resolver.ResolutionError, match="cannot match manifest version"):
        resolver.match_project_version(tags, "GNOME/gnome-shell", "52.0")


def test_parse_element_subprojects():
    aliases = resolver.load_aliases(FIXTURE_MANIFEST)
    base_vars = resolver.load_project_variables(FIXTURE_MANIFEST)
    module, pending = resolver.parse_element(
        FIXTURE_MANIFEST,
        "elements/core/app.bst",
        aliases,
        base_vars,
    )
    assert pending["project_path"] == "GNOME/app"
    assert module["subprojects"] == [
        {
            "name": "gvc",
            "directory": "subprojects/gvc",
            "repo_url": "https://gitlab.gnome.org/GNOME/gvc.git",
            "ref": "e" * 40,
            "commit": "e" * 40,
        },
        {
            "name": "gvdb",
            "directory": "subprojects/gvdb",
            "repo_url": "https://gitlab.gnome.org/GNOME/gvdb.git",
            "ref": "f" * 40,
            "commit": "f" * 40,
        },
    ]


def test_select_first_stable_repo_tag_uses_api_order():
    tags = [("3.60.0", "a" * 40), ("3.97.0", "b" * 40), ("3.59.90", "c" * 40)]
    assert resolver.select_first_stable_repo_tag(tags, "gnome-terminal") == {
        "version": "3.60.0",
        "tag": "3.60.0",
        "commit": "a" * 40,
    }


def test_external_pins_are_preferred_over_latest_stable():
    fake = fake_tag_resolver()
    modules, unresolved = resolver.resolve_fallback_modules(
        {"pipewire": ["pipewire-snap"], "wireplumber": ["pipewire-snap"]},
        FIXTURE_LOCAL_SOURCES,
        fake,
        external_pins=fake_external_pins(),
    )
    assert unresolved == []
    assert modules["pipewire"]["origin"] == "freedesktop-sdk"
    assert modules["pipewire"]["version"] == "1.6.11"
    assert modules["pipewire"]["commit"] == "A" * 40
    assert modules["wireplumber"]["version"] == "0.5.19"
    assert modules["wireplumber"]["commit"] == "B" * 40
    # The latest-stable fixture data is 1.6.12/0.5.21; pins win.
    assert modules["pipewire"]["tag"] != "1.6.12"


def test_manifest_gnomeos_pins_are_authoritative(tmp_path):
    aliases = resolver.load_aliases(FIXTURE_MANIFEST)
    base_variables = resolver.load_project_variables(FIXTURE_MANIFEST)
    pins = resolver.load_external_pins(
        FIXTURE_MANIFEST, tmp_path / "out", None, aliases, base_variables
    )
    assert pins["libfprint"]["origin"] == "gnome-build-meta"
    assert pins["libfprint"]["tag"] == "v1.94.100"
    assert pins["libfprint"]["version"] == "1.94.100"
    assert pins["libfprint"]["source_element"] == "elements/gnomeos-deps/libfprint.bst"
    assert pins["fprintd"]["tag"] == "v1.94.5"
    assert pins["alsa-ucm-conf"]["tag"] == "v1.2.16.1"
    assert pins["alsa-ucm-conf"]["version"] == "1.2.16.1"


def test_build_lockfile_shape_patches_fallbacks_and_build_order(tmp_path):
    output_dir = tmp_path / "out"
    output_dir.mkdir(parents=True, exist_ok=True)
    aliases = resolver.load_aliases(FIXTURE_MANIFEST)
    base_variables = resolver.load_project_variables(FIXTURE_MANIFEST)
    external_pins = resolver.load_external_pins(
        FIXTURE_MANIFEST, output_dir, None, aliases, base_variables
    )
    external_pins.update(fake_external_pins())
    lockfile = resolver.build_lockfile(
        project_root=FIXTURE_MANIFEST,
        output_dir=output_dir,
        manifest={"tag": "51.2", "commit": "f" * 40},
        target="stable",
        tag_resolver=fake_tag_resolver(),
        local_sources_dir=FIXTURE_LOCAL_SOURCES,
        external_pins=external_pins,
    )

    assert lockfile["schema_version"] == 1
    assert lockfile["target"] == "stable"
    assert lockfile["manifest"] == {
        "project": "GNOME/gnome-build-meta",
        "tag": "51.2",
        "commit": "f" * 40,
        "tarball_url": "https://gitlab.gnome.org/GNOME/gnome-build-meta/-/archive/51.2/gnome-build-meta-51.2.tar.gz",
    }
    assert any(
        item["module"] == "gnome-shell-extension-ubuntu-dock"
        and item["snap"] == "gnome-desktop-runtime"
        for item in lockfile["unresolved"]
    )

    modules = lockfile["modules"]
    expected_modules = {
        "demo",
        "helper",
        "lib",
        "app",
        "gnome-session",
        "at-spi2-core",
        "orca",
        "gjs",
        "boltd",
        "colord",
        "gvfs",
        "gvfs-daemon",
        "gvfs-client",
        "ibus",
        "ibus-daemon",
        "libibus",
        "xdg-desktop-portal-base",
        "xdg-desktop-portal",
        "pipewire",
        "wireplumber",
        "accountsservice",
        "geoclue",
        "speech-dispatcher",
        "espeak-ng",
        "xkeyboard-config",
        "wayland",
        "wayland-protocols",
        "alsa-ucm-conf",
        "fprintd",
        "libfprint",
        "gnome-terminal",
        "gnome-keyring",
        "libgnomekbd",
        "libwnck",
        "gcr3",
        "provd",
    }
    assert expected_modules <= set(modules)
    required_keys = {
        "name",
        "origin",
        "kind",
        "element_path",
        "source_element",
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
        "depends",
        "build_depends",
        "runtime_depends",
        "snaps",
    }
    for name, module in modules.items():
        assert name == module["name"]
        assert required_keys <= set(module)

    # Manifest GNOME module resolved through the tags API.
    app = modules["app"]
    assert app["origin"] == "gnome-build-meta"
    assert app["element_path"] == "elements/core/app.bst"
    assert app["source_element"] == "elements/core/app.bst"
    assert app["version"] == "51.2"
    assert app["repo_url"] == "https://gitlab.gnome.org/GNOME/app.git"
    assert app["tag"] == "51.2"
    assert app["commit"] == "d" * 40
    assert app["tar_url"] == "https://download.gnome.org/sources/app/51/app-51.2.tar.xz"
    assert app["tar_sha256"] == "d" * 64
    assert app["meson_options"] == ["-Dapp=true"]
    assert len(app["subprojects"]) == 2
    assert "sdk/demo.bst" in app["build_depends"]
    assert "core-deps/lib.bst" in app["depends"]
    assert "gnome-desktop-runtime" in modules["gjs"]["snaps"]
    assert "gnome-desktop-runtime" in modules["boltd"]["snaps"]

    # Manifest git module on GNOME GitLab: version matched to exact tag.
    helper = modules["helper"]
    assert helper["version"] == "2.3.4"
    assert helper["tag"] == "v2.3.4"
    assert helper["commit"] == "b" * 40
    assert helper["repo_url"] == "https://gitlab.gnome.org/GNOME/helper.git"

    # sdk-deps sources: gvfs and ibus are concrete, and filter elements
    # inherit their wrapped element's source metadata.
    gvfs = modules["gvfs"]
    assert gvfs["version"] == "1.62.0"
    assert gvfs["tag"] == "1.62.0"
    assert gvfs["commit"] == "9" * 40
    assert gvfs["repo_url"] == "https://gitlab.gnome.org/GNOME/gvfs.git"
    assert modules["gvfs-daemon"]["source_element"] == "elements/sdk-deps/gvfs.bst"
    assert modules["gvfs-daemon"]["version"] == "1.62.0"
    assert modules["gvfs-daemon"]["commit"] == "9" * 40
    assert modules["gvfs-client"]["tar_url"].endswith("gvfs-1.62.0.tar.xz")

    ibus = modules["ibus"]
    assert ibus["version"] == "1.5.35-beta1"
    assert ibus["tag"] == "1.5.35-beta1"
    assert ibus["commit"] == "8" * 40
    assert ibus["repo_url"] == "https://github.com/ibus/ibus.git"
    assert ibus["tar_url"] == (
        "https://github.com/ibus/ibus/releases/download/"
        "1.5.35-beta1/ibus-1.5.35-beta1.tar.gz"
    )
    assert modules["ibus-daemon"]["source_element"] == "elements/sdk-deps/ibus.bst"
    assert modules["ibus-daemon"]["commit"] == "8" * 40
    assert modules["libibus"]["source_element"] == "elements/sdk-deps/ibus.bst"
    assert "gnome-desktop-runtime" in modules["ibus"]["snaps"]

    # xdg-desktop-portal filter inherits the concrete base source.
    xdp = modules["xdg-desktop-portal"]
    assert xdp["version"] == "1.22.1"
    assert xdp["tag"] == "1.22.1"
    assert xdp["commit"] == "1234567890123456789012345678901234567890"
    assert xdp["repo_url"] == "https://github.com/flatpak/xdg-desktop-portal.git"
    assert xdp["source_element"] == "elements/core-deps/xdg-desktop-portal-base.bst"
    assert xdp["meson_options"] == ["-Dtests=disabled", "-Ddocumentation=disabled"]
    assert xdp["subprojects"][0]["name"] == "libglnx"

    # Non-GNOME manifest git module keeps the manifest ref tag and commit.
    assert modules["boltd"]["tag"] == "0.9.11"
    assert modules["boltd"]["commit"] == "5" * 40
    assert modules["colord"]["tag"] == "1.4.8"
    assert modules["colord"]["commit"] == "6" * 40
    assert "colord-snap" in modules["colord"]["snaps"]
    assert "boltd-snap" in modules["boltd"]["snaps"]

    # Patch file copied into output-dir/patches and recorded relative to output.
    assert modules["lib"]["patches"] == ["patches/demo/fix.patch"]
    copied_patch = output_dir / "patches" / "demo" / "fix.patch"
    assert copied_patch.is_file()
    assert "int fixed;" in copied_patch.read_text()

    # External pins from freedesktop-sdk / freedesktop-sdk-extra / gnomeos.
    pipewire = modules["pipewire"]
    assert pipewire["origin"] == "freedesktop-sdk"
    assert pipewire["version"] == "1.6.11"
    assert pipewire["tag"] == "1.6.11"
    assert pipewire["commit"] == "A" * 40
    assert pipewire["source_element"] == (
        "freedesktop-sdk.bst:elements/components/_private/pipewire-base.bst"
    )
    assert pipewire["snaps"] == ["gnome-desktop-runtime", "pipewire-snap"]
    assert modules["wireplumber"]["origin"] == "freedesktop-sdk"
    assert modules["wireplumber"]["version"] == "0.5.19"
    assert modules["wireplumber"]["commit"] == "B" * 40
    assert any(
        resolver.dependency_to_module(dep, modules) == "pipewire"
        for dep in modules["wireplumber"]["depends"]
    )
    assert modules["accountsservice"]["origin"] == "freedesktop-sdk-extra"
    assert modules["accountsservice"]["version"] == "26.27.3"
    assert modules["accountsservice"]["snaps"] == ["accountsservice-snap"]
    assert modules["geoclue"]["origin"] == "freedesktop-sdk"
    assert modules["geoclue"]["version"] == "2.8.2"
    assert modules["speech-dispatcher"]["origin"] == "freedesktop-sdk-extra"
    assert modules["speech-dispatcher"]["version"] == "0.12.1"
    assert any(
        resolver.dependency_to_module(dep, modules) == "espeak-ng"
        for dep in modules["speech-dispatcher"]["depends"]
    )
    assert modules["espeak-ng"]["version"] == "1.52.0"
    assert modules["espeak-ng"]["snaps"] == ["ubuntu-desktop-a11y"]
    assert modules["xkeyboard-config"]["version"] == "2.49"
    assert modules["xkeyboard-config"]["tag"] == "xkeyboard-config-2.49"
    assert modules["xkeyboard-config"]["snaps"] == [
        "gnome-desktop-runtime",
        "ubuntu-desktop-a11y",
    ]
    assert modules["wayland"]["origin"] == "freedesktop-sdk"
    assert modules["wayland"]["version"] == "1.26.0"
    assert modules["wayland"]["tag"] == "1.26.0"
    assert modules["wayland"]["commit"] == "3" * 40
    assert modules["wayland"]["repo_url"] == "https://gitlab.freedesktop.org/wayland/wayland.git"
    assert modules["wayland"]["source_element"] == (
        "freedesktop-sdk.bst:elements/components/wayland.bst"
    )
    assert modules["wayland"]["snaps"] == ["gnome-desktop-runtime"]
    assert modules["wayland-protocols"]["origin"] == "freedesktop-sdk"
    assert modules["wayland-protocols"]["version"] == "1.50"
    assert modules["wayland-protocols"]["tag"] == "1.50"
    assert modules["wayland-protocols"]["commit"] == "4" * 40
    assert modules["wayland-protocols"]["repo_url"] == (
        "https://gitlab.freedesktop.org/wayland/wayland-protocols.git"
    )
    assert modules["wayland-protocols"]["source_element"] == (
        "freedesktop-sdk.bst:elements/components/wayland-protocols.bst"
    )
    assert modules["wayland-protocols"]["snaps"] == ["gnome-desktop-runtime"]
    assert modules["alsa-ucm-conf"]["origin"] == "gnome-build-meta"
    assert modules["alsa-ucm-conf"]["version"] == "1.2.16.1"
    assert modules["alsa-ucm-conf"]["tag"] == "v1.2.16.1"
    assert modules["alsa-ucm-conf"]["source_element"] == (
        "elements/gnomeos-deps/alsa-ucm-conf.bst"
    )
    assert modules["alsa-ucm-conf"]["snaps"] == [
        "gnome-desktop-runtime",
        "pipewire-snap",
    ]
    assert modules["fprintd"]["origin"] == "gnome-build-meta"
    assert modules["fprintd"]["tag"] == "v1.94.5"
    assert any(
        resolver.dependency_to_module(dep, modules) == "libfprint"
        for dep in modules["fprintd"]["depends"]
    )
    assert modules["libfprint"]["origin"] == "gnome-build-meta"
    assert modules["libfprint"]["tag"] == "v1.94.100"
    assert modules["libfprint"]["version"] == "1.94.100"
    assert modules["libfprint"]["snaps"] == ["fprintd-snap"]

    # Explicit GNOME upstream mappings and legacy gcr3.
    assert modules["gnome-terminal"]["tag"] == "3.60.0"
    assert modules["gnome-terminal"]["version"] == "3.60.0"
    assert modules["gnome-terminal"]["commit"] == "6" * 40
    assert modules["gnome-terminal"]["snaps"] == ["gnome-desktop-runtime"]
    assert modules["gnome-keyring"]["tag"] == "51.1"
    assert modules["gnome-keyring"]["commit"] == "8" * 40
    assert modules["gnome-keyring"]["snaps"] == [
        "gnome-desktop-runtime",
        "provd-snap",
    ]
    assert modules["gnome-keyring"]["depends"] == ["gcr3"]
    assert modules["gcr3"]["version"] == "3.41.2"
    assert modules["gcr3"]["tag"] == "3.41.2"
    assert modules["gcr3"]["commit"] == "e" * 40
    assert modules["gcr3"]["snaps"] == [
        "gnome-desktop-runtime",
        "provd-snap",
    ]
    assert modules["libgnomekbd"]["tag"] == "3.28.1"
    assert modules["libgnomekbd"]["snaps"] == ["gnome-desktop-runtime"]
    assert modules["libwnck"]["tag"] == "43.3"
    assert modules["libwnck"]["snaps"] == ["ubuntu-desktop-a11y"]

    provd = modules["provd"]
    assert provd["origin"] == "local-sources"
    assert provd["repo_url"] == "https://github.com/example/ubuntu-desktop-provision"
    assert provd["tag"] is None
    assert provd["ref"] == "core26-provd"
    assert provd["commit"] == "7" * 40
    assert provd["snaps"] == ["provd-snap"]

    # Build order is a full topological order.
    build_order = lockfile["build_order"]
    assert set(build_order) == set(modules)
    assert len(build_order) == len(modules)
    position = {name: index for index, name in enumerate(build_order)}
    assert position["helper"] < position["demo"]
    assert position["lib"] < position["demo"]
    assert position["demo"] < position["app"]
    assert position["accountsservice"] < position["app"]
    assert position["gvfs"] < position["gvfs-daemon"]
    assert position["ibus"] < position["ibus-daemon"]
    assert position["pipewire"] < position["wireplumber"]
    assert position["espeak-ng"] < position["speech-dispatcher"]
    assert position["libfprint"] < position["fprintd"]
    assert position["gcr3"] < position["gnome-keyring"]

    # Lockfile writes deterministically.
    written = resolver.write_lockfile(lockfile, output_dir)
    first = written.read_text()
    resolver.write_lockfile(lockfile, output_dir)
    assert written.read_text() == first
    data = json.loads(first)
    assert data["manifest"]["tag"] == "51.2"


def test_missing_manifest_tag_fails_clearly(tmp_path):
    fake = fake_tag_resolver(tags_by_project={"GNOME/demo": [("51.1", "0" * 40)]})
    with pytest.raises(resolver.ResolutionError, match="GNOME/demo"):
        resolver.build_lockfile(
            project_root=FIXTURE_MANIFEST,
            output_dir=tmp_path / "out",
            manifest={"tag": "51.2", "commit": "f" * 40},
            target="stable",
            tag_resolver=fake,
            local_sources_dir=FIXTURE_LOCAL_SOURCES,
        )


def test_unresolved_fallback_is_reported_not_guessed(tmp_path):
    fake = fake_tag_resolver(
        repo_tags={"https://gitlab.freedesktop.org/geoclue/geoclue.git": []}
    )
    lockfile = resolver.build_lockfile(
        project_root=FIXTURE_MANIFEST,
        output_dir=tmp_path / "out",
        manifest={"tag": "51.2", "commit": "f" * 40},
        target="stable",
        tag_resolver=fake,
        local_sources_dir=FIXTURE_LOCAL_SOURCES,
    )
    assert "geoclue" not in lockfile["modules"]
    assert any(
        item["module"] == "geoclue" and item["snap"] == "geoclue-snap"
        for item in lockfile["unresolved"]
    )


def test_required_snaps_cover_requested_repositories():
    assert set(resolver.REQUIRED_SNAPS) == {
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
    }
