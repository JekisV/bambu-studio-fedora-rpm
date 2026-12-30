# SPDX-License-Identifier: MIT
#
# Unofficial RPM packaging.
# The SPDX identifier above applies to this spec file, not to Bambu Studio.
#
# License below identifies the main application. Before public distribution,
# audit the complete bundled dependency set for the selected upstream tag.

%{!?upstream_version:%global upstream_version 0}
%{!?package_release:%global package_release 1}

%global app_prefix /opt/bambu-studio

# FFmpeg 7.0.2 libswscale inline assembly fails with GCC LTO enabled.
# Apply before RPM expands the build flags for every build section.
%global _lto_cflags %{nil}

# Separate debuginfo packaging is out of scope for this initial build.
%global debug_package %{nil}

Name:           bambu-studio
Version:        %{upstream_version}
Release:        %{package_release}%{?dist}
Summary:        Unofficial Fedora package of Bambu Studio

License:        AGPL-3.0-only
URL:            https://github.com/bambulab/BambuStudio
Source0:        BambuStudio-%{version}.tar.gz

ExclusiveArch:  x86_64

BuildRequires:  gcc
BuildRequires:  gcc-c++
BuildRequires:  make
BuildRequires:  cmake
BuildRequires:  ninja-build
BuildRequires:  git
BuildRequires:  patch
BuildRequires:  autoconf
BuildRequires:  automake
BuildRequires:  libtool
BuildRequires:  m4
BuildRequires:  perl
BuildRequires:  perl-FindBin
BuildRequires:  gettext
BuildRequires:  texinfo
BuildRequires:  pkgconf-pkg-config
BuildRequires:  extra-cmake-modules
BuildRequires:  nasm
BuildRequires:  yasm
BuildRequires:  curl
BuildRequires:  wget
BuildRequires:  tar
BuildRequires:  gzip
BuildRequires:  bzip2
BuildRequires:  unzip
BuildRequires:  zstd
BuildRequires:  python3
BuildRequires:  file
BuildRequires:  desktop-file-utils
BuildRequires:  nodejs
BuildRequires:  npm

BuildRequires:  gtk3-devel
BuildRequires:  pkgconfig(webkit2gtk-4.1)
BuildRequires:  pkgconfig(osmesa)
BuildRequires:  mesa-libGL-devel
BuildRequires:  mesa-libGLU-devel
BuildRequires:  wayland-devel
BuildRequires:  wayland-protocols-devel
BuildRequires:  libxkbcommon-devel
BuildRequires:  eglexternalplatform-devel
BuildRequires:  cairo-devel
BuildRequires:  dbus-devel
BuildRequires:  gstreamer1-devel
BuildRequires:  gstreamer1-plugins-base-devel
BuildRequires:  gstreamermm-devel
BuildRequires:  libsecret-devel
BuildRequires:  libmspack-devel
BuildRequires:  openssl-devel
BuildRequires:  libcurl-devel
BuildRequires:  libquadmath-devel
BuildRequires:  bzip2-devel
BuildRequires:  zlib-devel
BuildRequires:  x264-devel

Requires:       ca-certificates

Recommends:     mesa-dri-drivers
Recommends:     glibc-langpack-en
Recommends:     gstreamer1-plugins-good
Recommends:     gstreamer1-plugin-openh264

%description
Bambu Studio is a 3D printing slicer.

This is an unofficial Fedora RPM built from a selected upstream source tag.
The application and its private bundled libraries are installed under
/opt/bambu-studio.

This package is not affiliated with or endorsed by Bambu Lab.

%prep
%setup -q -n BambuStudio-%{version}

%build
%set_build_flags

printf 'CFLAGS=%s\n' "$CFLAGS"
printf 'CXXFLAGS=%s\n' "$CXXFLAGS"
printf 'LDFLAGS=%s\n' "$LDFLAGS"

# Fail before compiling dependencies if LTO is accidentally reintroduced.
for flags in "$CFLAGS" "$CXXFLAGS" "$LDFLAGS"; do
    case " $flags " in
        *" -flto "*|*" -flto="*|*" -ffat-lto-objects "*)
            echo "ERROR: LTO flags are still enabled: $flags" >&2
            exit 1
            ;;
    esac
done

# Dependencies build their individual projects in parallel.
# Keep the outer dependency build serial to avoid excessive memory use.
cmake -S deps -B deps-build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DDESTDIR:PATH="$PWD/deps-build/destdir" \
    -DDEP_WX_GTK3=ON \
    -DJPEG_VERSION=6

cmake --build deps-build --parallel 1

cmake -S . -B app-build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_PREFIX_PATH:PATH="$PWD/deps-build/destdir/usr/local" \
    -DCMAKE_INSTALL_PREFIX:PATH=%{app_prefix} \
    -DCMAKE_INSTALL_BINDIR:PATH=bin \
    -DSLIC3R_STATIC=ON \
    -DSLIC3R_GTK=3 \
    -DSLIC3R_FHS=OFF \
    -DBBL_RELEASE_TO_PUBLIC=1 \
    -DBBL_INTERNAL_TESTING=0 \
    -DSLIC3R_BUILD_TESTS=OFF

cmake --build app-build

# Preserve dependency sources, patches, download caches and build metadata.
# This archive can be large. It is an additional build artifact, not part
# of the installed binary RPM.
tar -I 'zstd -3 -T2' \
    -cf "%{_sourcedir}/dependency-build-tree.tar.zst" \
    deps-build

# Preserve discovered dependency license notices.
mkdir -p dependency-licenses

find deps-build -type f \
    \( -iname 'license*' -o -iname 'copying*' -o -iname 'copyright*' \) \
    -exec cp --parents -t dependency-licenses {} +

%install
DESTDIR="%{buildroot}" cmake --install app-build

test -x "%{buildroot}%{app_prefix}/bin/bambu-studio"
test -d "%{buildroot}%{app_prefix}/resources"

install -d "%{buildroot}%{_bindir}"

cat > "%{buildroot}%{_bindir}/bambu-studio" <<'EOF'
#!/bin/sh

export LD_LIBRARY_PATH="/opt/bambu-studio/bin:/opt/bambu-studio${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

exec /opt/bambu-studio/bin/bambu-studio "$@"
EOF

chmod 0755 "%{buildroot}%{_bindir}/bambu-studio"

install -D -m 0644 \
    src/platform/unix/BambuStudio.desktop \
    "%{buildroot}%{_datadir}/applications/bambu-studio.desktop"

for size in 32 128 192; do
    icon="resources/images/BambuStudio_${size}px.png"

    if test -f "$icon"; then
        install -D -m 0644 "$icon" \
            "%{buildroot}%{_datadir}/icons/hicolor/${size}x${size}/apps/BambuStudio.png"
    fi
done

%check
desktop-file-validate \
    "%{buildroot}%{_datadir}/applications/bambu-studio.desktop"

%files
%license LICENSE
%license dependency-licenses
%doc SOURCE-INFO.txt

%{app_prefix}
%{_bindir}/bambu-studio
%{_datadir}/applications/bambu-studio.desktop
%{_datadir}/icons/hicolor/*/apps/BambuStudio.png
