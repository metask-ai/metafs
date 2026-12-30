#!/bin/sh
# MetaFS one-line installer (POSIX sh, no jq/sudo/Zig/git-clone required).
#
# Default CDN: Cloudflare R2 (https://metafs.metask.ai) with mandatory SHA-256 verification.
#
# Usage:
#   curl -fsSL https://metafs.metask.ai/install.sh | sh
#   curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto
#   curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --uninstall
#
# Flags:
#   --auto                    Install binary + standalone skill + auto-detect Antigravity/Claude/Codex plugins
#   --all                     Install binary + skill + Antigravity/Claude/Codex plugins
#   --with-skill              Install standalone SKILL.md to ~/.agents/skills/metafs/SKILL.md
#   --with-antigravity        Install Antigravity plugin to ~/.gemini/config/plugins/metafs
#   --with-claude             Install Claude Code plugin via offline marketplace bundle
#   --with-codex              Install Codex plugin via offline marketplace bundle
#   --init-codex-hooks <dir>  Write project-local <dir>/.codex/hooks.json (zero global ~/.codex/hooks.json edit)
#   --uninstall               Remove installed MetaFS binary, offline bundle, skill, and Antigravity plugin
#   -h, --help                Show help
#
# Environment variables:
#   METAFS_VERSION        Release version/tag to install (default: latest; accepts 2.0.0 or v2.0.0)
#   METAFS_INSTALL_DIR    Binary directory (default: $HOME/.local/bin)
#   METAFS_SHARE_DIR      Offline plugin/marketplace dir (default: $HOME/.local/share/metafs)
#   METAFS_BASE_URL       Download base URL (default: https://metafs.metask.ai)
#   METAFS_REPO           Fallback GitHub repo when METAFS_BASE_URL points to GitHub (default: metask-ai/metafs)

set -eu

TMP_DIR=""
STAGE_BIN=""

WITH_AUTO=0
WITH_SKILL=0
WITH_ANTIGRAVITY=0
WITH_CLAUDE=0
WITH_CODEX=0
DO_UNINSTALL=0
INIT_CODEX_HOOKS_DIR=""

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

warn() {
    printf 'warning: %s\n' "$*" >&2
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
MetaFS installer (Cloudflare R2 CDN, mandatory SHA-256 verification)

Usage:
  curl -fsSL https://metafs.metask.ai/install.sh | sh
  curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto

Options:
  --auto                    Install binary + skill + auto-detect Antigravity/Claude Code/Codex plugins
  --all                     Install binary + skill + Antigravity, Claude Code, and Codex plugins
  --with-skill              Install standalone SKILL.md (~/.agents/skills/metafs/SKILL.md)
  --with-antigravity        Install Antigravity plugin (~/.gemini/config/plugins/metafs)
  --with-claude             Install Claude Code plugin (offline marketplace -> claude plugin install)
  --with-codex              Install Codex plugin (offline marketplace -> codex plugin add)
  --init-codex-hooks <dir>  Install project-local <dir>/.codex/hooks.json (no global ~/.codex/hooks.json edit)
  --uninstall               Remove MetaFS binary, skill, offline bundle, and Antigravity plugin
  -h, --help                Show this help
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --auto) WITH_AUTO=1 ;;
            --all)
                WITH_SKILL=1
                WITH_ANTIGRAVITY=1
                WITH_CLAUDE=1
                WITH_CODEX=1
                ;;
            --with-skill) WITH_SKILL=1 ;;
            --with-antigravity | --with-plugin) WITH_ANTIGRAVITY=1 ;;
            --with-claude) WITH_CLAUDE=1 ;;
            --with-codex) WITH_CODEX=1 ;;
            --uninstall) DO_UNINSTALL=1 ;;
            --init-codex-hooks)
                shift
                [ "$#" -gt 0 ] || die "--init-codex-hooks requires a repository directory argument."
                INIT_CODEX_HOOKS_DIR="$1"
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1 (run with --help)"
                ;;
        esac
        shift
    done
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

is_github_releases_base() {
    case "$1" in
        *github.com/*/releases*) return 0 ;;
        *) return 1 ;;
    esac
}

resolve_version() {
    _raw_ver="${METAFS_VERSION:-}"

    if [ -z "$_raw_ver" ] || [ "$_raw_ver" = "latest" ]; then
        _raw_tag=""
        if ! is_github_releases_base "$BASE_URL"; then
            _ver_file="${TMP_DIR}/VERSION"
            if download_file "${BASE_URL}/latest/VERSION" "$_ver_file" 2>/dev/null; then
                _raw_tag="$(awk 'NF { gsub(/\r/, ""); print $1; exit }' "$_ver_file")"
            fi
        fi

        if [ -z "$_raw_tag" ] && is_github_releases_base "$BASE_URL" && [ "$DOWNLOADER" = "curl" ]; then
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
            _sums_latest_url="${BASE_URL}/latest/SHA256SUMS.txt"
            if is_github_releases_base "$BASE_URL"; then
                _sums_latest_url="${BASE_URL}/latest/download/SHA256SUMS.txt"
            fi
            if ! download_file "$_sums_latest_url" "$_latest_sums"; then
                die "Could not resolve latest release from ${BASE_URL}. Set METAFS_VERSION explicitly."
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
            die "Invalid METAFS_VERSION '${_raw_ver}'. Expected a version like '2.0.0' or 'v2.0.0'."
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

install_skill_from_pkg() {
    _pkg_dir="$1"
    _src_skill="${_pkg_dir}/skills/metafs/SKILL.md"
    if [ ! -f "$_src_skill" ]; then
        warn "Bundle missing skills/metafs/SKILL.md; skipping standalone skill install."
        return 0
    fi
    _skill_dst="${HOME}/.agents/skills/metafs"
    mkdir -p "$_skill_dst"
    cp "$_src_skill" "${_skill_dst}/SKILL.md"
    info "Installed standalone skill: ${_skill_dst}/SKILL.md"
}

install_antigravity_from_pkg() {
    _pkg_dir="$1"
    _src_plugin="${_pkg_dir}/plugins/metafs"
    if [ ! -d "$_src_plugin" ]; then
        warn "Bundle missing plugins/metafs; skipping Antigravity plugin install."
        return 0
    fi
    _plugin_dst="${METAFS_PLUGIN_DIR:-${HOME}/.gemini/config/plugins/metafs}"
    mkdir -p "$(dirname "$_plugin_dst")"
    _stage="$(dirname "$_plugin_dst")/.metafs.stage.$$"
    rm -rf "$_stage"
    cp -R "$_src_plugin" "$_stage"
    rm -rf "$_plugin_dst"
    mv "$_stage" "$_plugin_dst"
    info "Installed Antigravity plugin: ${_plugin_dst}"
}

stage_offline_marketplace() {
    _pkg_dir="$1"
    _mp_dir="${SHARE_DIR}/marketplace"
    mkdir -p "$SHARE_DIR"
    _stage="${SHARE_DIR}/.marketplace.stage.$$"
    rm -rf "$_stage"
    mkdir -p "${_stage}/plugins"
    cp -R "${_pkg_dir}/plugins/metafs" "${_stage}/plugins/metafs"
    if [ -d "${_pkg_dir}/.claude-plugin" ]; then
        cp -R "${_pkg_dir}/.claude-plugin" "${_stage}/.claude-plugin"
    fi
    if [ -d "${_pkg_dir}/.agents" ]; then
        cp -R "${_pkg_dir}/.agents" "${_stage}/.agents"
    fi
    rm -rf "$_mp_dir"
    mv "$_stage" "$_mp_dir"
    # Stable symlink for project-local .codex/hooks.json template
    rm -f "${SHARE_DIR}/plugin"
    ln -s "${_mp_dir}/plugins/metafs" "${SHARE_DIR}/plugin"
    printf '%s' "$_mp_dir"
}

install_claude_from_marketplace() {
    _mp_dir="$1"
    if command -v claude >/dev/null 2>&1; then
        if claude plugin marketplace add "$_mp_dir" >/dev/null 2>&1; then
            claude plugin marketplace update metafs >/dev/null 2>&1 || :
            if claude plugin install metafs@metafs >/dev/null 2>&1; then
                claude plugin update metafs@metafs >/dev/null 2>&1 || :
                info "Installed Claude Code plugin: metafs@metafs (from ${_mp_dir})"
                return 0
            fi
        fi
        warn "Claude CLI auto-install needed interactive confirmation; staged offline plugin at ${_mp_dir}/plugins/metafs"
        info "  Run inside Claude Code: /plugin install metafs --marketplace ${_mp_dir}"
        info "  Or per-session:         claude --plugin-dir ${_mp_dir}/plugins/metafs"
    else
        info "Staged Claude Code plugin at ${_mp_dir}/plugins/metafs (install via: claude --plugin-dir ${_mp_dir}/plugins/metafs)"
    fi
}

install_codex_from_marketplace() {
    _mp_dir="$1"
    if command -v codex >/dev/null 2>&1; then
        if codex plugin marketplace add "$_mp_dir" >/dev/null 2>&1 && \
           codex plugin add metafs@metafs >/dev/null 2>&1; then
            info "Installed Codex plugin: metafs@metafs (MCP + skills, from ${_mp_dir})"
            info "  Optional project-local Codex hooks (SessionStart + PreToolUse, zero global ~/.codex edit):"
            info "    curl -fsSL ${BASE_URL}/install.sh | sh -s -- --init-codex-hooks <repo-dir>"
            return 0
        fi
        warn "Codex CLI auto-install did not complete; staged offline marketplace at ${_mp_dir}"
        info "  Run manually: codex plugin marketplace add ${_mp_dir} && codex plugin add metafs@metafs"
    else
        info "Staged Codex plugin marketplace at ${_mp_dir}"
    fi
}

write_project_codex_hooks() {
    _repo_dir="$1"
    [ -d "$_repo_dir" ] || die "Directory not found: ${_repo_dir}"
    _hook_script="${SHARE_DIR}/plugin/scripts/claude-hook.mjs"
    if [ ! -f "$_hook_script" ]; then
        die "MetaFS plugin scripts not staged at ${_hook_script}. Run install.sh --auto (or --with-codex) first."
    fi
    _target_dir="${_repo_dir}/.codex"
    _target_file="${_target_dir}/hooks.json"
    if [ -f "$_target_file" ]; then
        die "${_target_file} already exists (refusing to overwrite; merge manually using ${SHARE_DIR}/plugin/templates/codex-hooks.json)."
    fi
    mkdir -p "$_target_dir"
    cat > "$_target_file" <<EOF
{
  "hooks": {
    "SessionStart": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "node \"${_hook_script}\" session-start",
            "timeout": 5
          }
        ]
      }
    ],
    "PreToolUse": [
      {
        "matcher": "^(Bash|shell|exec_command|local_shell|Edit|Write|MultiEdit)$",
        "hooks": [
          {
            "type": "command",
            "command": "node \"${_hook_script}\" pre-tool-use",
            "timeout": 5
          }
        ]
      }
    ]
  }
}
EOF
    info "Wrote project-local Codex hooks: ${_target_file} (review/trust with /hooks in Codex)"
}

do_uninstall() {
    rm -f "${INSTALL_DIR}/metafs"
    rm -rf "${SHARE_DIR}"
    rm -rf "${HOME}/.agents/skills/metafs"
    rm -rf "${METAFS_PLUGIN_DIR:-${HOME}/.gemini/config/plugins/metafs}"
    info "Removed MetaFS binary (${INSTALL_DIR}/metafs), offline bundle (${SHARE_DIR}), standalone skill, and Antigravity plugin."
    if command -v claude >/dev/null 2>&1; then
        info "If installed in Claude Code, also run: claude plugin uninstall metafs@metafs"
    fi
    if command -v codex >/dev/null 2>&1; then
        info "If installed in Codex, also run: codex plugin remove metafs@metafs"
    fi
    info "Note: Per-project <repo>/.metafs/ directories (and optional ~/.metafs/resources.db if created) are untouched; remove manually if no longer needed."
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
    parse_args "$@"

    METAFS_REPO="${METAFS_REPO:-metask-ai/metafs}"
    BASE_URL="${METAFS_BASE_URL:-https://metafs.metask.ai}"
    BASE_URL="$(strip_trailing_slashes "$BASE_URL")"

    if [ -n "${METAFS_INSTALL_DIR:-}" ]; then
        INSTALL_DIR="$METAFS_INSTALL_DIR"
    elif [ -n "${HOME:-}" ]; then
        INSTALL_DIR="${HOME}/.local/bin"
    else
        die "HOME is unset; please set METAFS_INSTALL_DIR explicitly."
    fi

    if [ -n "${METAFS_SHARE_DIR:-}" ]; then
        SHARE_DIR="$METAFS_SHARE_DIR"
    elif [ -n "${HOME:-}" ]; then
        SHARE_DIR="${HOME}/.local/share/metafs"
    else
        die "HOME is unset; please set METAFS_SHARE_DIR explicitly."
    fi

    if [ "$DO_UNINSTALL" -eq 1 ]; then
        do_uninstall
        exit 0
    fi

    if [ -n "$INIT_CODEX_HOOKS_DIR" ]; then
        write_project_codex_hooks "$INIT_CODEX_HOOKS_DIR"
        exit 0
    fi

    check_dependencies
    detect_target

    TMP_DIR="$(mktemp -d)"
    resolve_version

    PKG_NAME="metafs-${VERSION}-${TARGET}"
    ARCHIVE_NAME="${PKG_NAME}.tar.gz"
    if is_github_releases_base "$BASE_URL"; then
        SUMS_URL="${BASE_URL}/download/${TAG}/SHA256SUMS.txt"
        ARCHIVE_URL="${BASE_URL}/download/${TAG}/${ARCHIVE_NAME}"
    else
        SUMS_URL="${BASE_URL}/${TAG}/SHA256SUMS.txt"
        ARCHIVE_URL="${BASE_URL}/${TAG}/${ARCHIVE_NAME}"
    fi

    SUMS_PATH="${TMP_DIR}/SHA256SUMS.txt"
    ARCHIVE_PATH="${TMP_DIR}/${ARCHIVE_NAME}"

    info "Installing MetaFS ${TAG} (${TARGET}) from ${BASE_URL}..."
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
    PKG_DIR="${TMP_DIR}/${PKG_NAME}"
    EXTRACTED_BIN="${PKG_DIR}/metafs"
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

    if [ "$WITH_AUTO" -eq 1 ]; then
        WITH_SKILL=1
        if [ -d "${HOME}/.gemini" ]; then
            WITH_ANTIGRAVITY=1
        fi
        if command -v claude >/dev/null 2>&1 || [ -d "${HOME}/.claude" ]; then
            WITH_CLAUDE=1
        fi
        if command -v codex >/dev/null 2>&1 || [ -d "${HOME}/.codex" ]; then
            WITH_CODEX=1
        fi
    fi

    if [ "$WITH_SKILL" -eq 1 ]; then
        install_skill_from_pkg "$PKG_DIR"
    fi
    if [ "$WITH_ANTIGRAVITY" -eq 1 ]; then
        install_antigravity_from_pkg "$PKG_DIR"
    fi
    if [ "$WITH_CLAUDE" -eq 1 ] || [ "$WITH_CODEX" -eq 1 ]; then
        MP_DIR="$(stage_offline_marketplace "$PKG_DIR")"
        if [ "$WITH_CLAUDE" -eq 1 ]; then
            install_claude_from_marketplace "$MP_DIR"
        fi
        if [ "$WITH_CODEX" -eq 1 ]; then
            install_codex_from_marketplace "$MP_DIR"
        fi
    fi

    print_path_hint "$INSTALL_DIR"
}

main "$@"
