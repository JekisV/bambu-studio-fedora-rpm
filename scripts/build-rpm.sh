#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

set -Eeuo pipefail
export LC_ALL=C.UTF-8
export LANG=C.UTF-8
umask 022

ROOT="$(pwd)"
WORK="${ROOT}/.build"
OUT="${ROOT}/artifacts"
TOPDIR="${WORK}/rpmbuild"

mkdir -p "${OUT}/logs"
exec > >(tee "${OUT}/logs/build.log") 2>&1

trap 'echo "ERROR at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR

: "${UPSTREAM_TAG:?UPSTREAM_TAG must be provided}"
: "${PACKAGE_RELEASE:=1}"
: "${BUILD_JOBS:=2}"

# Restrict input to the format used for ordinary Bambu Studio tags.
# Never evaluate an input as shell code.
if [[ ! "${UPSTREAM_TAG}" =~ ^[[:alnum:]][[:alnum:]._+-]*$ ]]; then
    echo "ERROR: unsupported tag format: ${UPSTREAM_TAG}"
    echo "Use an exact upstream tag, without refs/tags/."
    exit 1
fi

if [[ ! "${PACKAGE_RELEASE}" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: PACKAGE_RELEASE must be a positive integer"
    exit 1
fi

case "${BUILD_JOBS}" in
    1|2|4) ;;
    *)
        echo "ERROR: BUILD_JOBS must be 1, 2 or 4"
        exit 1
        ;;
esac

if [[ "$(rpm -E '%{fedora}')" != "45" ]]; then
    echo "ERROR: this script must run inside Fedora 45"
    exit 1
fi

if [[ "$(uname -m)" != "x86_64" ]]; then
    echo "ERROR: this implementation supports x86_64 only"
    exit 1
fi

test -f "${ROOT}/packaging/bambu-studio.spec"

dnf -y install \
    ca-certificates \
    git \
    tar \
    gzip \
    zstd \
    python3 \
    python3-pip \
    rpm-build \
    redhat-rpm-config \
    dnf5-plugins

dnf -y install \
    "https://download1.rpmfusion.org/free/fedora/rpmfusion-free-release-45.noarch.rpm"

mkdir -p \
    "${TOPDIR}/BUILD" \
    "${TOPDIR}/BUILDROOT" \
    "${TOPDIR}/RPMS" \
    "${TOPDIR}/SOURCES" \
    "${TOPDIR}/SPECS" \
    "${TOPDIR}/SRPMS" \
    "${OUT}/RPMS" \
    "${OUT}/SRPMS" \
    "${OUT}/sources"

# Prevent an accidental reuse of an earlier source checkout.
if [[ -e "${WORK}/upstream" ]]; then
    echo "ERROR: ${WORK}/upstream already exists; use a clean workspace"
    exit 1
fi

git init "${WORK}/upstream"
git -C "${WORK}/upstream" remote add origin \
    https://github.com/bambulab/BambuStudio.git

# Fetch an explicit tag ref: a branch with the same name is not accepted.
git -C "${WORK}/upstream" fetch --depth=1 origin \
    "refs/tags/${UPSTREAM_TAG}:refs/tags/${UPSTREAM_TAG}"

COMMIT="$(
    git -C "${WORK}/upstream" rev-parse \
        "refs/tags/${UPSTREAM_TAG}^{commit}"
)"

git -C "${WORK}/upstream" checkout --detach "${COMMIT}"
git -C "${WORK}/upstream" submodule update --init --recursive

# Read the application version from the selected source revision.
VERSION="$(
    python3 - "${WORK}/upstream/version.inc" <<'PY'
import pathlib
import re
import sys

text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
match = re.search(
    r'set\s*\(\s*SLIC3R_VERSION\s+"(\d+(?:\.\d+){2,3})"\s*\)',
    text,
)

if not match:
    raise SystemExit(
        "Cannot parse numeric SLIC3R_VERSION from version.inc"
    )

# Normalize leading zeroes for RPM versioning.
print(".".join(str(int(part)) for part in match.group(1).split(".")))
PY
)"

RPM_RELEASE="${PACKAGE_RELEASE}.git${COMMIT:0:12}"
SOURCE_DATE_EPOCH="$(
    git -C "${WORK}/upstream" show -s --format=%ct "${COMMIT}"
)"
export SOURCE_DATE_EPOCH

SOURCE_NAME="BambuStudio-${VERSION}"
SOURCE_DIR="${WORK}/${SOURCE_NAME}"

if [[ -e "${SOURCE_DIR}" ]]; then
    echo "ERROR: source destination already exists: ${SOURCE_DIR}"
    exit 1
fi

mv "${WORK}/upstream" "${SOURCE_DIR}"

{
    echo "Upstream repository: https://github.com/bambulab/BambuStudio"
    echo "Upstream tag: ${UPSTREAM_TAG}"
    echo "Upstream commit: ${COMMIT}"
    echo "RPM version: ${VERSION}"
    echo "RPM release: ${RPM_RELEASE}.fc45"
    echo "Build jobs: ${BUILD_JOBS}"
    echo
    echo "Submodule revisions:"
    git -C "${SOURCE_DIR}" submodule status --recursive
} | tee "${OUT}/build-info.txt"

cp "${OUT}/build-info.txt" "${SOURCE_DIR}/SOURCE-INFO.txt"

tar \
    --exclude=.git \
    --sort=name \
    --mtime="@${SOURCE_DATE_EPOCH}" \
    --owner=0 \
    --group=0 \
    --numeric-owner \
    -C "${WORK}" \
    -czf "${TOPDIR}/SOURCES/${SOURCE_NAME}.tar.gz" \
    "${SOURCE_NAME}"

SPEC="${TOPDIR}/SPECS/bambu-studio.spec"
cp "${ROOT}/packaging/bambu-studio.spec" "${SPEC}"

dnf -y builddep \
    --define "upstream_version ${VERSION}" \
    --define "package_release ${RPM_RELEASE}" \
    "${SPEC}"

# builddep can upgrade libzstd without upgrading the already installed zstd
# CLI. Update both packages after the dependency transaction, before building.
dnf -y --refresh upgrade zstd libzstd libzstd-devel

rpm -q zstd libzstd libzstd-devel
zstd --version

# Exercise the exact compressor used by the spec before a lengthy build.
ZSTD_TEST_DIR="$(mktemp -d "${WORK}/zstd-check.XXXXXX")"
printf 'Bambu Studio RPM zstd preflight\n' > "${ZSTD_TEST_DIR}/probe.txt"
mkdir "${ZSTD_TEST_DIR}/restored"

tar -I 'zstd -3 -T2' \
    -cf "${ZSTD_TEST_DIR}/probe.tar.zst" \
    -C "${ZSTD_TEST_DIR}" probe.txt

tar -I 'zstd -d' \
    -xf "${ZSTD_TEST_DIR}/probe.tar.zst" \
    -C "${ZSTD_TEST_DIR}/restored"

cmp "${ZSTD_TEST_DIR}/probe.txt" "${ZSTD_TEST_DIR}/restored/probe.txt"
rm -rf -- "${ZSTD_TEST_DIR}"
echo "zstd compression/decompression preflight passed."

# Use an isolated, pinned CMake for the initial implementation.
# Older dependency projects may not configure with the latest CMake.
python3 -m venv "${WORK}/cmake-venv"
"${WORK}/cmake-venv/bin/python" -m pip install \
    --disable-pip-version-check \
    --only-binary=:all: \
    "cmake==3.31.6"

export PATH="${WORK}/cmake-venv/bin:${PATH}"
export CMAKE_BUILD_PARALLEL_LEVEL="${BUILD_JOBS}"

cmake --version
gcc --version
rpm --version
df -h "${ROOT}"

rpm -qa | sort > "${OUT}/installed-packages.txt"

rpmbuild -ba "${SPEC}" \
    --define "_topdir ${TOPDIR}" \
    --define "upstream_version ${VERSION}" \
    --define "package_release ${RPM_RELEASE}"

cp -a "${TOPDIR}/RPMS/." "${OUT}/RPMS/"
cp -a "${TOPDIR}/SRPMS/." "${OUT}/SRPMS/"
cp "${SPEC}" "${OUT}/bambu-studio.spec"

cp "${TOPDIR}/SOURCES/${SOURCE_NAME}.tar.gz" \
    "${OUT}/sources/"

cp "${TOPDIR}/SOURCES/dependency-build-tree.tar.zst" \
    "${OUT}/sources/"

(
    cd "${OUT}"

    find RPMS SRPMS sources \
        -type f -print0 \
        | sort -z \
        | xargs -0 sha256sum > SHA256SUMS
)

echo
echo "Build finished. Binary packages:"
find "${OUT}/RPMS" -type f -name '*.rpm' -print
