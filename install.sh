#!/bin/sh
# MetaFS one-line installer (POSIX sh, no jq or sudo required).
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/metask-ai/metafs/main/install.sh | sh
#
# Environment variables:
#   METAFS_VERSION      Release version/tag to install (default: latest; accepts 1.0.0 or v1.0.0)
#   METAFS_INSTALL_DIR  Target directory (default: $HOME/.local/bin)
#   METAFS_REPO         GitHub repository (default: metask-ai/metafs)
#   METAFS_BASE_URL     Releases base URL (default: https://github.com/$METAFS_REPO/releases)

set -eu

TMP_DIR=""
STAGE_BIN=""

cleanup() {
    if [ -n "$STAGE_BIN" ] && [ -e "$STAGE_BIN" ]; then
        rm -f "$STAGE_BIN" >/dev/null 2>&1 || :
    fi
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR" >/dev/null 2>&1 || :
    fi
}

trap 'cleanup' EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

info() {
    printf '%s\n' "$*"
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        die "Required command not found: $1"
    fi
}

strip_trailing_slashes() {
    _url="$1"
    while :; do
        case "$_url" in
            /) break ;;
            */) _url="${_url%/}" ;;
            *) break ;;
        esac
    done
    printf '%s' "$_url"
}

check_dependencies() {
    for _cmd in uname tar awk mktemp mkdir cp chmod mv rm; do
        require_cmd "$_cmd"
    done

    if command -v curl >/dev/null 2>&1; then
        DOWNLOADER="curl"
    elif command -v wget >/dev/null 2>&1; then
        DOWNLOADER="wget"
    else
        die "Either 'curl' or 'wget' is required to download MetaFS."
    fi

    if command -v sha256sum >/dev/null 2>&1; then
        HASHER="sha256sum"
    elif command -v shasum >/dev/null 2>&1; then
        HASHER="shasum"
    else
        die "Either 'sha256sum' or 'shasum' is required for mandatory SHA-256 verification."
    fi
}

detect_target() {
    _os="$(uname -s)"
    _arch="$(uname -m)"
    _supported="aarch64-macos, x86_64-linux-musl, aarch64-linux-musl"

    case "$_os" in
        Darwin)
            case "$_arch" in
                arm64 | aarch64)
                    TARGET="aarch64-macos"
                    ;;
                x86_64)
                    _translated=""
                    if command -v sysctl >/dev/null 2>&1; then
                        _translated="$(sysctl -n sysctl.proc_translated 2>/dev/null || :)"
                    fi
                    if [ "$_translated" = "1" ]; then
                        info "Detected Rosetta 2 on Apple Silicon; selecting native aarch64-macos binary."
                        TARGET="aarch64-macos"
                    else
                        die "Unsupported platform: Darwin x86_64 (Intel macOS has no prebuilt binary). Supported targets: ${_supported}. Build from source with: zig build -Doptimize=ReleaseSafe"
                    fi
                    ;;
                *)
                    die "Unsupported architecture on macOS: ${_arch}. Supported targets: ${_supported}. Build from source with: zig build -Doptimize=ReleaseSafe"
                    ;;
            esac
            ;;
        Linux)
            case "$_arch" in
                x86_64 | amd64)
                    TARGET="x86_64-linux-musl"
                    ;;
                aarch64 | arm64)
                    TARGET="aarch64-linux-musl"
                    ;;
                *)
                    die "Unsupported architecture on Linux: ${_arch}. Supported targets: ${_supported}. Build from source with: zig build -Doptimize=ReleaseSafe"
                    ;;
            esac
            ;;
        *)
            die "Unsupported operating system: ${_os} (${_arch}). Supported targets: ${_supported}. Build from source with: zig build -Doptimize=ReleaseSafe"
            ;;
    esac
}

download_file() {
    _dl_url="$1"
    _dl_dest="$2"
    if [ "$DOWNLOADER" = "curl" ]; then
        curl -fsSL --retry 3 --retry-delay 1 -o "$_dl_dest" "$_dl_url"
    else
        wget -qO "$_dl_dest" "$_dl_url"
    fi
}

resolve_version() {
    _raw_ver="${METAFS_VERSION:-}"

    if [ -z "$_raw_ver" ] || [ "$_raw_ver" = "latest" ]; then
        _raw_tag=""
        if [ "$DOWNLOADER" = "curl" ]; then
            _effective_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "${BASE_URL}/latest" 2>/dev/null || :)"
            case "$_effective_url" in
                */tag/*)
                    _raw_tag="${_effective_url##*/tag/}"
                    _raw_tag="${_raw_tag%%\?*}"
                    _raw_tag="${_raw_tag%%\#*}"
                    _raw_tag="${_raw_tag%%/*}"
                    ;;
            esac
        fi

        if [ -z "$_raw_tag" ]; then
            _latest_sums="${TMP_DIR}/latest-sums.txt"
            if ! download_file "${BASE_URL}/latest/download/SHA256SUMS.txt" "$_latest_sums"; then
                die "Could not resolve latest release from ${BASE_URL}/latest. Set METAFS_VERSION explicitly."
            fi
            _detected_ver="$(awk -v tgt="$TARGET" '
                NF >= 2 {
                    name = $2
                    sub(/^\*/, "", name)
                    sub(/\r$/, "", name)
                    prefix = "metafs-"
                    suffix = "-" tgt ".tar.gz"
                    plen = length(prefix)
                    slen = length(suffix)
                    if (length(name) > plen + slen &&
                        substr(name, 1, plen) == prefix &&
                        substr(name, length(name) - slen + 1, slen) == suffix) {
                        print substr(name, plen + 1, length(name) - plen - slen)
                        exit
                    }
                }
            ' "$_latest_sums")"
            if [ -n "$_detected_ver" ]; then
                _raw_tag="v${_detected_ver}"
            fi
        fi

        if [ -z "$_raw_tag" ]; then
            die "Could not resolve latest release tag for target '${TARGET}'. Set METAFS_VERSION explicitly."
        fi
        _raw_ver="$_raw_tag"
    fi

    VERSION="${_raw_ver#v}"
    case "$VERSION" in
        "" | .* | *..* | *[!0-9A-Za-z._+-]*)
            die "Invalid METAFS_VERSION '${_raw_ver}'. Expected a version like '1.0.0' or 'v1.0.0'."
            ;;
    esac
    TAG="v${VERSION}"
}

compute_sha256() {
    if [ "$HASHER" = "sha256sum" ]; then
        sha256sum "$1" | awk '{ print tolower($1) }'
    else
        shasum -a 256 "$1" | awk '{ print tolower($1) }'
    fi
}

verify_sha256() {
    _sums_file="$1"
    _archive_path="$2"
    _archive_name="$3"

    _expected="$(awk -v target="$_archive_name" '
        NF >= 2 {
            name = $2
            sub(/^\*/, "", name)
            sub(/\r$/, "", name)
            if (name == target) {
                count++
                digest = tolower($1)
            }
        }
        END {
            if (count == 1) {
                print digest
            } else if (count > 1) {
                print "DUPLICATE"
            }
        }
    ' "$_sums_file")"

    if [ -z "$_expected" ]; then
        die "No checksum entry for '${_archive_name}' in SHA256SUMS.txt."
    fi
    if [ "$_expected" = "DUPLICATE" ]; then
        die "Multiple checksum entries found for '${_archive_name}' in SHA256SUMS.txt."
    fi
    case "$_expected" in
        *[!0-9a-f]*)
            die "Invalid SHA-256 digest in SHA256SUMS.txt for '${_archive_name}': '${_expected}'."
            ;;
    esac
    if [ "${#_expected}" -ne 64 ]; then
        die "Invalid SHA-256 digest length in SHA256SUMS.txt for '${_archive_name}': expected 64 hex chars."
    fi

    _actual="$(compute_sha256 "$_archive_path")"
    case "$_actual" in
        *[!0-9a-f]*)
            die "Failed to compute valid SHA-256 digest for '${_archive_name}'."
            ;;
    esac
    if [ "${#_actual}" -ne 64 ]; then
        die "Failed to compute 64-char SHA-256 digest for '${_archive_name}'."
    fi

    if [ "$_actual" != "$_expected" ]; then
        die "SHA-256 mismatch for ${_archive_name}: expected ${_expected}, got ${_actual}."
    fi
}

print_path_hint() {
    _dir="$1"
    case ":${PATH:-}:" in
        *":${_dir}:"* | *":${_dir}/:"*)
            return 0
            ;;
    esac

    _shell_name="${SHELL:-}"
    _shell_name="${_shell_name##*/}"

    printf '\nNote: %s is not in your PATH.\n' "$_dir"
    case "$_shell_name" in
        zsh)
            printf 'Add it to your shell profile:\n'
            printf "  echo 'export PATH=\"%s:\$PATH\"' >> ~/.zshrc && source ~/.zshrc\n" "$_dir"
            ;;
        bash)
            printf 'Add it to your shell profile:\n'
            printf "  echo 'export PATH=\"%s:\$PATH\"' >> ~/.bashrc && source ~/.bashrc\n" "$_dir"
            ;;
        fish)
            printf 'Add it to your fish PATH:\n'
            printf "  fish_add_path '%s'\n" "$_dir"
            ;;
        *)
            printf 'Add it to your shell profile:\n'
            printf "  echo 'export PATH=\"%s:\$PATH\"' >> ~/.profile\n" "$_dir"
            ;;
    esac
}

main() {
    METAFS_REPO="${METAFS_REPO:-metask-ai/metafs}"
    BASE_URL="${METAFS_BASE_URL:-https://github.com/${METAFS_REPO}/releases}"
    BASE_URL="$(strip_trailing_slashes "$BASE_URL")"

    if [ -n "${METAFS_INSTALL_DIR:-}" ]; then
        INSTALL_DIR="$METAFS_INSTALL_DIR"
    elif [ -n "${HOME:-}" ]; then
        INSTALL_DIR="${HOME}/.local/bin"
    else
        die "HOME is unset; please set METAFS_INSTALL_DIR explicitly."
    fi

    check_dependencies
    detect_target

    TMP_DIR="$(mktemp -d)"
    resolve_version

    PKG_NAME="metafs-${VERSION}-${TARGET}"
    ARCHIVE_NAME="${PKG_NAME}.tar.gz"
    SUMS_URL="${BASE_URL}/download/${TAG}/SHA256SUMS.txt"
    ARCHIVE_URL="${BASE_URL}/download/${TAG}/${ARCHIVE_NAME}"

    SUMS_PATH="${TMP_DIR}/SHA256SUMS.txt"
    ARCHIVE_PATH="${TMP_DIR}/${ARCHIVE_NAME}"

    info "Installing MetaFS ${TAG} (${TARGET})..."
    info "Downloading ${SUMS_URL}"
    if ! download_file "$SUMS_URL" "$SUMS_PATH"; then
        die "Failed to download checksums from ${SUMS_URL}."
    fi

    info "Downloading ${ARCHIVE_URL}"
    if ! download_file "$ARCHIVE_URL" "$ARCHIVE_PATH"; then
        die "Failed to download release archive from ${ARCHIVE_URL}."
    fi

    verify_sha256 "$SUMS_PATH" "$ARCHIVE_PATH" "$ARCHIVE_NAME"
    info "SHA-256 verification passed."

    tar -xzf "$ARCHIVE_PATH" -C "$TMP_DIR"
    EXTRACTED_BIN="${TMP_DIR}/${PKG_NAME}/metafs"
    if [ ! -f "$EXTRACTED_BIN" ]; then
        die "Archive did not contain expected binary at ${PKG_NAME}/metafs."
    fi

    mkdir -p "$INSTALL_DIR"
    INSTALL_DIR="$(CDPATH= cd -- "$INSTALL_DIR" && pwd)"

    STAGE_BIN="$(mktemp "${INSTALL_DIR}/.metafs.tmp.XXXXXX")"
    cp "$EXTRACTED_BIN" "$STAGE_BIN"
    chmod 0755 "$STAGE_BIN"
    mv -f "$STAGE_BIN" "${INSTALL_DIR}/metafs"
    STAGE_BIN=""

    INSTALLED_VERSION="$("${INSTALL_DIR}/metafs" --version)"
    info "Installed ${INSTALL_DIR}/metafs"
    info "Verified: ${INSTALLED_VERSION}"

    print_path_hint "$INSTALL_DIR"
}

main "$@"
