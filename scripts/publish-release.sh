#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

set -Eeuo pipefail
umask 022

MODE="${1:-}"
case "$MODE" in
    prepare|publish) ;;
    *)
        echo "Usage: bash scripts/publish-release.sh prepare|publish" >&2
        exit 1
        ;;
esac

export ARTIFACT_DIR="${ARTIFACT_DIR:-${PWD}/artifacts}"
export PUBLIC_DIR="${PUBLIC_DIR:-${PWD}/publication}"

if [[ "$MODE" == prepare ]]; then
    python3 <<'PY'
import hashlib
import os
import pathlib
import shutil

src = pathlib.Path(os.environ["ARTIFACT_DIR"])
dst = pathlib.Path(os.environ["PUBLIC_DIR"])
limit = 2 * 1024 * 1024 * 1024


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def select_one(directory, pattern):
    paths = sorted(p for p in (src / directory).rglob(pattern) if p.is_file())
    if len(paths) != 1:
        raise SystemExit(
            f"Expected exactly one {directory}/{pattern}, found {len(paths)}"
        )
    if paths[0].is_symlink():
        raise SystemExit(f"Unexpected package symlink: {paths[0]}")
    return paths[0]


binary = select_one("RPMS", "*.rpm")
source = select_one("SRPMS", "*.src.rpm")
info = src / "build-info.txt"
if not info.is_file() or info.is_symlink() or info.stat().st_size == 0:
    raise SystemExit("Missing or invalid build-info.txt")

# Verify only the selected packages against the builder's original manifest.
# Other build outputs remain internal and are NOT published.
build_manifest = {}
for line in (src / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
    parts = line.split(maxsplit=1)
    if len(parts) != 2:
        raise SystemExit("Malformed original build checksum manifest")
    checksum, name = parts
    if name.startswith("*"):
        name = name[1:]
    if name in build_manifest:
        raise SystemExit(f"Duplicate path in original build manifest: {name}")
    build_manifest[name] = checksum

packages = [(binary, binary.name), (source, source.name)]
checksums = {}
for path, name in packages:
    original_name = path.relative_to(src).as_posix()
    actual = digest(path)
    if build_manifest.get(original_name) != actual:
        raise SystemExit(f"Original package checksum mismatch: {original_name}")
    checksums[name] = actual

# Do not split oversized files: the public set must contain exactly four files.
for path in [binary, source, info]:
    if path.stat().st_size >= limit:
        raise SystemExit(f"File exceeds the release asset size limit: {path.name}")

dst.mkdir(parents=True, exist_ok=False)
for path, name in packages:
    shutil.copyfile(path, dst / name)
    if digest(dst / name) != checksums[name]:
        raise SystemExit(f"Copied package checksum mismatch: {name}")
shutil.copyfile(info, dst / "build-info.txt")

with (dst / "SHA256SUMS").open("w", encoding="utf-8", newline="\n") as manifest:
    for _, name in packages:
        manifest.write(f"{checksums[name]}  {name}\n")
PY
fi

# Apply the same strict allowlist before Actions upload and before publication.
python3 <<'PY'
import hashlib
import os
import pathlib
import re

root = pathlib.Path(os.environ["PUBLIC_DIR"])
entries = list(root.iterdir())
pattern = re.compile(
    r"bambu-studio-(\d+(?:\.\d+){2,3})-"
    r"([A-Za-z0-9][A-Za-z0-9._+~^]*)\.fc45\.(x86_64|src)\.rpm"
)
packages = []
for path in entries:
    match = pattern.fullmatch(path.name)
    if match:
        packages.append((path, match))
binaries = [(path, match) for path, match in packages if match[3] == "x86_64"]
sources = [(path, match) for path, match in packages if match[3] == "src"]
if len(binaries) != 1 or len(sources) != 1:
    raise SystemExit("Expected one versioned Fedora 45 x86_64 RPM and one SRPM")
if binaries[0][1].groups()[:2] != sources[0][1].groups()[:2]:
    raise SystemExit("Binary RPM and SRPM must have the same version and release")
package_names = {binaries[0][0].name, sources[0][0].name}
expected = package_names | {"build-info.txt", "SHA256SUMS"}
if {p.name for p in entries} != expected:
    raise SystemExit("Publication directory must contain exactly the four allowed files")
for path in entries:
    if path.is_symlink() or not path.is_file() or path.stat().st_size == 0:
        raise SystemExit(f"Invalid publication file: {path.name}")
    if path.stat().st_size >= 2 * 1024 * 1024 * 1024:
        raise SystemExit(f"Release asset too large: {path.name}")

lines = (root / "SHA256SUMS").read_text(encoding="utf-8").splitlines()
if len(lines) != 2:
    raise SystemExit("SHA256SUMS must contain exactly two entries")

seen = set()
for line in lines:
    match = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
    if not match or match[2] not in package_names or match[2] in seen:
        raise SystemExit("Invalid or duplicate SHA256SUMS entry")
    checksum, name = match.groups()
    seen.add(name)
    digest = hashlib.sha256()
    with (root / name).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != checksum:
        raise SystemExit(f"Publication checksum mismatch: {name}")
if seen != package_names:
    raise SystemExit("Missing package checksum")
print("Publication set verified: exactly four files, exactly two package checksums.")
PY

if [[ "$MODE" == prepare ]]; then
    exit 0
fi

: "${GH_TOKEN:?GH_TOKEN is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${GITHUB_SHA:?GITHUB_SHA is required}"
: "${GITHUB_RUN_NUMBER:?GITHUB_RUN_NUMBER is required}"
: "${GITHUB_RUN_ATTEMPT:?GITHUB_RUN_ATTEMPT is required}"
: "${UPSTREAM_TAG:?UPSTREAM_TAG is required}"
: "${PACKAGE_RELEASE:?PACKAGE_RELEASE is required}"

if [[ ! "$UPSTREAM_TAG" =~ ^[[:alnum:]][[:alnum:]._+-]*$ ]] ||
   [[ ! "$PACKAGE_RELEASE" =~ ^[1-9][0-9]*$ ]] ||
   [[ ! "$GITHUB_RUN_NUMBER" =~ ^[1-9][0-9]*$ ]] ||
   [[ ! "$GITHUB_RUN_ATTEMPT" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: invalid publication parameters" >&2
    exit 1
fi

RELEASE_TAG="fedora45-${UPSTREAM_TAG}-r${PACKAGE_RELEASE}-run${GITHUB_RUN_NUMBER}-a${GITHUB_RUN_ATTEMPT}"
git check-ref-format "refs/tags/${RELEASE_TAG}"

NOTES_FILE="$(mktemp)"
trap 'rm -f -- "$NOTES_FILE"' EXIT

{
    printf '# Unofficial Bambu Studio RPM for Fedora 45 / x86_64\n\n'
    printf 'Upstream tag: `%s`. Packaging release: `%s`.\n\n' \
        "$UPSTREAM_TAG" "$PACKAGE_RELEASE"
    printf 'Published files: one versioned binary RPM, the matching versioned SRPM, `build-info.txt`, `SHA256SUMS`.\n\n'
    printf 'SHA256SUMS contains only the two RPM checksums. Original package filenames retain version, release and architecture.\n\n'
    printf 'Validation passed: installation in a clean Fedora 45 container, package verification, desktop file validation and ELF dependency checks. GUI, slicing and printer connectivity were not tested.\n\n'
    printf 'The RPM is unsigned. Checksums are not RPM signatures.\n\n'
    printf 'The SRPM follows the existing network-dependent build recipe; it is not a self-contained offline bundle of every third-party source.\n\n'
    printf 'Packaging commit: `%s`. See build-info.txt for upstream and submodule revisions.\n' "$GITHUB_SHA"
} > "$NOTES_FILE"

# Strict validation above guarantees one matching package in each array.
# Publish those two files and the two fixed metadata files, nothing else.
shopt -s nullglob
binary_assets=("$PUBLIC_DIR"/bambu-studio-*.fc45.x86_64.rpm)
source_assets=("$PUBLIC_DIR"/bambu-studio-*.fc45.src.rpm)
assets=(
    "${binary_assets[0]}"
    "${source_assets[0]}"
    "$PUBLIC_DIR/build-info.txt"
    "$PUBLIC_DIR/SHA256SUMS"
)

# Upload everything to a draft first. A failed upload must not publish it.
gh release create "$RELEASE_TAG" \
    --repo "$GITHUB_REPOSITORY" \
    --target "$GITHUB_SHA" \
    --title "Bambu Studio ${UPSTREAM_TAG} - Fedora 45 x86_64 (r${PACKAGE_RELEASE}, run ${GITHUB_RUN_NUMBER}.${GITHUB_RUN_ATTEMPT})" \
    --notes-file "$NOTES_FILE" \
    --draft \
    --latest=false

gh release upload "$RELEASE_TAG" "${assets[@]}" \
    --repo "$GITHUB_REPOSITORY"

gh release edit "$RELEASE_TAG" \
    --repo "$GITHUB_REPOSITORY" \
    --draft=false \
    --latest=false

RELEASE_URL="$(gh release view "$RELEASE_TAG" \
    --repo "$GITHUB_REPOSITORY" --json url --jq '.url')"
printf 'Published release: %s\n' "$RELEASE_URL"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '## Published RPM\n\n[Download the four release files](%s)\n' \
        "$RELEASE_URL" >> "$GITHUB_STEP_SUMMARY"
fi
