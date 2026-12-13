#!/bin/sh
# ==============================================================================
# File:        install-workstation-v1.8.sh
# Version:     1.8
# Description: Modular, idempotent FreeBSD 15.x / 16-CURRENT (amd64) workstation
#              post-installation script:
#              - Primary user discovery (UID 1000/1001) + bsddialog confirmation
#              - Keymap detection + locale setup (login.conf, SDDM, Wayland)
#              - NVIDIA 620 / 580 LTS / 470 & Optimus routing + dual verification:
#                kernel OSVERSION ABI + exact NVRM userland/kmod version sync,
#                ZFS-safe /usr/ports Git refresh, automatic rebuild & pkg lock
#              - KWin Wayland software cursor fix (KWIN_FORCE_SW_CURSOR=1)
#              - Plasma 6 / XFCE / MATE, Rocky Linux 9, PipeWire, CUPS/FUSE
# Author:      System Administration Team
# License:     BSD-2-Clause
# ==============================================================================

set -eu

SCRIPT_VERSION="1.8"
BACKTITLE="FreeBSD Workstation Post-Installer v${SCRIPT_VERSION}"
TMP_WORK_FILE=""
TMP_ATOMIC_FILE=""

VM_GUEST="none"
CPU_VENDOR="unknown"
KERN_OSVER=""
HAS_INTEL_IGPU="no"
NVIDIA_PCI_ID=""
NVIDIA_MODEL=""
NVIDIA_ARCH=""
NVIDIA_BRANCH=""
KMOD_ABI_STATUS="n/a"

TARGET_USER=""
TARGET_UID=""
TARGET_GID=""
TARGET_HOME=""

VT_KEYMAP="ch-fr.kbd"
XKB_LAYOUT="ch"
XKB_VARIANT="fr"
SUGGESTED_LOCALE="fr_CH.UTF-8"
LOCALE_CHOICE="fr_CH.UTF-8"

DETECTED_GPU="scfb"
GPU_CHOICE="scfb"
DE_CHOICES="plasma6"
DM_CHOICE="sddm"
EXTRA_CHOICES=""
AUDIO_UNIT_CHOICE="keep"

# ------------------------------------------------------------------------------
# Cleanup handler for temporary files and file descriptor 3
# ------------------------------------------------------------------------------
cleanup() {
    if [ -n "${TMP_WORK_FILE}" ] && [ -f "${TMP_WORK_FILE}" ]; then
        rm -f "${TMP_WORK_FILE}"
    fi
    if [ -n "${TMP_ATOMIC_FILE}" ] && [ -f "${TMP_ATOMIC_FILE}" ]; then
        rm -f "${TMP_ATOMIC_FILE}"
    fi
    exec 3>&- 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# ------------------------------------------------------------------------------
# Helper: Run bsddialog keeping FD 1 on real TTY (FD 3) and capturing FD 2
# ------------------------------------------------------------------------------
tui_capture() {
    bsddialog --backtitle "${BACKTITLE}" "$@" 2>&1 1>&3 3>&-
}

radio_flag() {
    if [ "${DETECTED_GPU}" = "$1" ]; then
        printf 'on'
    else
        printf 'off'
    fi
}

# ------------------------------------------------------------------------------
# Helper: Atomic, idempotent file writer (stdin -> file with mode and owner)
# ------------------------------------------------------------------------------
write_file_atomic() {
    _wf_dest="$1"
    _wf_mode="$2"
    _wf_own="$3"
    _wf_dir="${_wf_dest%/*}"

    if [ -n "${_wf_dir}" ] && [ ! -d "${_wf_dir}" ]; then
        mkdir -p "${_wf_dir}"
    fi

    TMP_ATOMIC_FILE="${_wf_dest}.tmp.$$"
    cat > "${TMP_ATOMIC_FILE}"

    if [ ! -f "${_wf_dest}" ] || ! cmp -s "${TMP_ATOMIC_FILE}" "${_wf_dest}"; then
        chmod "${_wf_mode}" "${TMP_ATOMIC_FILE}"
        chown "${_wf_own}" "${TMP_ATOMIC_FILE}"
        mv "${TMP_ATOMIC_FILE}" "${_wf_dest}"
    else
        rm -f "${TMP_ATOMIC_FILE}"
        chmod "${_wf_mode}" "${_wf_dest}"
        chown "${_wf_own}" "${_wf_dest}"
    fi
    TMP_ATOMIC_FILE=""
}

ensure_user_dir() {
    _ud_path="$1"
    if [ ! -d "${_ud_path}" ]; then
        mkdir -p "${_ud_path}"
    fi
    chown "${TARGET_UID}:${TARGET_GID}" "${_ud_path}"
    chmod 0700 "${_ud_path}"
}

# ------------------------------------------------------------------------------
# Helper: Empty a directory (including ZFS mountpoints) while preserving .zfs
# ------------------------------------------------------------------------------
clear_dir_keep_zfs() {
    _cd_dir="$1"
    if [ ! -d "${_cd_dir}" ]; then
        return 0
    fi
    for _cd_item in "${_cd_dir}"/* "${_cd_dir}"/.[!.]* "${_cd_dir}"/..?*; do
        if [ ! -e "${_cd_item}" ] && [ ! -L "${_cd_item}" ]; then
            continue
        fi
        case "${_cd_item}" in
            "${_cd_dir}/.zfs")
                continue
                ;;
        esac
        rm -rf "${_cd_item}"
    done
}

install_packages() {
    env ASSUME_ALWAYS_YES="yes" pkg install -y "$@"
}

install_checked_packages() {
    _cnt="$#"
    _i=0
    while [ "${_i}" -lt "${_cnt}" ]; do
        _pkg="$1"
        shift
        if pkg rquery '%n' "${_pkg}" >/dev/null 2>&1; then
            set -- "$@" "${_pkg}"
        else
            printf 'Notice: Package "%s" unavailable in repo, skipping.\n' "${_pkg}"
        fi
        _i="$(( _i + 1 ))"
    done
    if [ "$#" -gt 0 ]; then
        env ASSUME_ALWAYS_YES="yes" pkg install -y "$@"
    fi
}

# ------------------------------------------------------------------------------
# Helper: Idempotent key="value" updater & deleter for /boot/loader.conf
# ------------------------------------------------------------------------------
set_loader_kv() {
    _lk="$1"
    _lv="$2"
    if [ ! -f "/boot/loader.conf" ]; then
        : > "/boot/loader.conf"
        chmod 0644 "/boot/loader.conf"
        chown root:wheel "/boot/loader.conf"
    fi
    TMP_WORK_FILE="/boot/loader.conf.tmp.$$"
    awk -v k="${_lk}" -v v="${_lv}" '
        BEGIN { done = 0; dq = "\"" }
        {
            s = $0; sub(/^[[:space:]]+/, "", s)
            if (index(s, "#") != 1 && (p = index(s, "=")) > 0) {
                ck = substr(s, 1, p - 1); gsub(/[[:space:]]/, "", ck)
                if (ck == k) {
                    if (!done) { print k "=" dq v dq; done = 1 }
                    next
                }
            }
            print $0
        }
        END { if (!done) print k "=" dq v dq }
    ' "/boot/loader.conf" > "${TMP_WORK_FILE}"
    if ! cmp -s "${TMP_WORK_FILE}" "/boot/loader.conf"; then
        chmod 0644 "${TMP_WORK_FILE}"
        chown root:wheel "${TMP_WORK_FILE}"
        mv "${TMP_WORK_FILE}" "/boot/loader.conf"
    else
        rm -f "${TMP_WORK_FILE}"
    fi
    TMP_WORK_FILE=""
}

del_loader_key() {
    _dk="$1"
    if [ ! -f "/boot/loader.conf" ]; then
        return 0
    fi
    TMP_WORK_FILE="/boot/loader.conf.tmp.$$"
    awk -v k="${_dk}" '
        {
            s = $0; sub(/^[[:space:]]+/, "", s)
            if (index(s, "#") != 1 && (p = index(s, "=")) > 0) {
                ck = substr(s, 1, p - 1); gsub(/[[:space:]]/, "", ck)
                if (ck == k) next
            }
            print $0
        }
    ' "/boot/loader.conf" > "${TMP_WORK_FILE}"
    if ! cmp -s "${TMP_WORK_FILE}" "/boot/loader.conf"; then
        chmod 0644 "${TMP_WORK_FILE}"
        chown root:wheel "${TMP_WORK_FILE}"
        mv "${TMP_WORK_FILE}" "/boot/loader.conf"
    else
        rm -f "${TMP_WORK_FILE}"
    fi
    TMP_WORK_FILE=""
}

# ------------------------------------------------------------------------------
# Helper: Idempotent key=value updater for /etc/sysctl.conf + live sysctl apply
# ------------------------------------------------------------------------------
set_sysctl_kv() {
    _sk="$1"
    _sv="$2"
    if [ ! -f "/etc/sysctl.conf" ]; then
        : > "/etc/sysctl.conf"
        chmod 0644 "/etc/sysctl.conf"
        chown root:wheel "/etc/sysctl.conf"
    fi
    TMP_WORK_FILE="/etc/sysctl.conf.tmp.$$"
    awk -v k="${_sk}" -v v="${_sv}" '
        BEGIN { done = 0 }
        {
            s = $0; sub(/^[[:space:]]+/, "", s)
            if (index(s, "#") != 1 && (p = index(s, "=")) > 0) {
                ck = substr(s, 1, p - 1); gsub(/[[:space:]]/, "", ck)
                if (ck == k) {
                    if (!done) { print k "=" v; done = 1 }
                    next
                }
            }
            print $0
        }
        END { if (!done) print k "=" v }
    ' "/etc/sysctl.conf" > "${TMP_WORK_FILE}"
    if ! cmp -s "${TMP_WORK_FILE}" "/etc/sysctl.conf"; then
        chmod 0644 "${TMP_WORK_FILE}"
        chown root:wheel "${TMP_WORK_FILE}"
        mv "${TMP_WORK_FILE}" "/etc/sysctl.conf"
    else
        rm -f "${TMP_WORK_FILE}"
    fi
    TMP_WORK_FILE=""
    sysctl "${_sk}=${_sv}" >/dev/null 2>&1 || true
}

ensure_fstab_mount() {
    _spec="$1"; _mp="$2"; _type="$3"; _opts="$4"
    if [ ! -d "${_mp}" ]; then
        mkdir -p "${_mp}"
    fi
    if [ -f "/etc/fstab" ]; then
        if ! awk -v mp="${_mp}" -v fst="${_type}" '
            BEGIN { f = 0 }
            $1 !~ /^#/ && ($2 == mp || $3 == fst) { f = 1 }
            END { exit (f ? 0 : 1) }
        ' "/etc/fstab"; then
            printf '%s\t%s\t%s\t%s\t0\t0\n' \
                "${_spec}" "${_mp}" "${_type}" "${_opts}" >> "/etc/fstab"
        fi
    fi
    mount "${_mp}" >/dev/null 2>&1 || true
}

# ------------------------------------------------------------------------------
# Helpers: FreeBSD-ports-kmods priority, OSVERSION & NVRM version alignment
#   NOTE: Never call kldunload on nvidia-drm / nvidia-modeset at runtime.
# ------------------------------------------------------------------------------
configure_kmods_repo_priority() {
    _pfile="/usr/local/etc/pkg/repos/20-kmods-priority.conf"
    if pkg -vv 2>/dev/null | grep -q '^  FreeBSD-ports-kmods:'; then
        _need_upd="no"
        if [ ! -f "${_pfile}" ]; then
            _need_upd="yes"
        fi
        printf 'FreeBSD-ports-kmods: { priority: 10 }\n' \
            | write_file_atomic "${_pfile}" "0644" "root:wheel"
        if [ "${_need_upd}" = "yes" ]; then
            env ASSUME_ALWAYS_YES="yes" pkg update -q
        fi
    fi
}

# Strip PORTEPOCH (,N), PORTREVISION (_N), and 7-digit OSVERSION (.1502000)
extract_nv_ver() {
    printf '%s\n' "$1" \
        | sed -e 's/,.*$//' -e 's/_.*$//' -e 's/\.[1-9][0-9][0-9][0-9][0-9][0-9][0-9]$//'
}

get_pkg_osver() {
    _go_name="$1"
    _go_ver="$(pkg query '%At:%Av' "${_go_name}" 2>/dev/null \
        | awk -F: '$1 == "FreeBSD_version" { print $2; exit }')"
    if [ -z "${_go_ver}" ]; then
        _go_ver="$(pkg query '%v' "${_go_name}" 2>/dev/null \
            | sed -n 's/.*\.\([1-9][0-9][0-9][0-9][0-9][0-9][0-9]\).*/\1/p')"
    fi
    printf '%s' "${_go_ver}"
}

get_pkg_nvver() {
    _gn_name="$1"
    _gn_raw="$(pkg query '%v' "${_gn_name}" 2>/dev/null || true)"
    if [ -z "${_gn_raw}" ]; then
        printf ''
        return 0
    fi
    extract_nv_ver "${_gn_raw}"
}

get_port_nvver() {
    _gp_orig="$1"
    if [ ! -f "/usr/ports/Mk/bsd.port.mk" ] || [ ! -f "/usr/ports/${_gp_orig}/Makefile" ]; then
        printf ''
        return 0
    fi
    _gp_raw="$(make -C "/usr/ports/${_gp_orig}" -V PKGVERSION 2>/dev/null || true)"
    if [ -z "${_gp_raw}" ]; then
        printf ''
        return 0
    fi
    extract_nv_ver "${_gp_raw}"
}

detect_ports_git_branch() {
    _dp_br="main"
    if pkg -vv 2>/dev/null | awk '/^  FreeBSD-ports:/,/^  \}/' | grep -q 'quarterly'; then
        _dp_q="$(git ls-remote --heads https://git.freebsd.org/ports.git '20[0-9][0-9]Q[1-4]' 2>/dev/null \
            | awk -F/ '{ print $NF }' | sort | tail -n 1 || true)"
        if [ -n "${_dp_q}" ]; then
            _dp_br="${_dp_q}"
        fi
    fi
    printf '%s' "${_dp_br}"
}

prepare_kernel_src() {
    _req_osver="$1"

    if [ ! -f "/usr/src/sys/sys/param.h" ]; then
        printf '==> Installing kernel sources for FreeBSD %s...\n' "${_req_osver}"
        if pkg info -e FreeBSD-kernel-generic >/dev/null 2>&1 \
           || pkg rquery -r FreeBSD-base '%n' FreeBSD-src-sys >/dev/null 2>&1; then
            env ASSUME_ALWAYS_YES="yes" pkg install -y -r FreeBSD-base FreeBSD-src-sys || return 1
        else
            install_packages "git"
            _sbr="$(uname -v | sed -n 's/.* \(releng\/[^ -]*\)-n[0-9]*.*/\1/p; s/.* \(stable\/[^ -]*\)-n[0-9]*.*/\1/p; s/.* \(main\)-n[0-9]*.*/\1/p')"
            if [ -z "${_sbr}" ]; then
                _rel="$(uname -r | cut -d- -f1)"
                _sbr="releng/${_rel}"
            fi
            mkdir -p "/usr/src"
            clear_dir_keep_zfs "/usr/src"
            if ! git clone --depth 1 --branch "${_sbr}" https://git.freebsd.org/src.git "/usr/src"; then
                clear_dir_keep_zfs "/usr/src"
                git -C "/usr/src" init || return 1
                git -C "/usr/src" remote add origin https://git.freebsd.org/src.git || return 1
                git -C "/usr/src" fetch --depth 1 origin "${_sbr}" || return 1
                git -C "/usr/src" checkout -f FETCH_HEAD || return 1
            fi
        fi
    fi

    _src_osver="$(awk '/^#define __FreeBSD_version[[:space:]]+/ { print $3; exit }' \
        /usr/src/sys/sys/param.h 2>/dev/null || true)"
    if [ "${_src_osver}" != "${_req_osver}" ]; then
        printf 'Warning: /usr/src OSVERSION (%s) differs from running kernel (%s).\n' \
            "${_src_osver:-missing}" "${_req_osver}" >&2
        return 1
    fi
    return 0
}

refresh_ports_tree() {
    _rp_br="$1"
    install_packages "git"
    printf '==> Synchronizing /usr/ports with Git branch "%s"...\n' "${_rp_br}"
    mkdir -p "/usr/ports"

    if [ -d "/usr/ports/.git" ]; then
        if git -C "/usr/ports" fetch --depth 1 origin "${_rp_br}" \
           && git -C "/usr/ports" reset --hard FETCH_HEAD \
           && git -C "/usr/ports" clean -fd; then
            return 0
        fi
    fi

    clear_dir_keep_zfs "/usr/ports"
    if git clone --depth 1 --branch "${_rp_br}" https://git.freebsd.org/ports.git "/usr/ports"; then
        return 0
    fi

    # Fallback if ZFS snapdir=visible exposes .zfs to git clone
    clear_dir_keep_zfs "/usr/ports"
    git -C "/usr/ports" init || return 1
    git -C "/usr/ports" remote add origin https://git.freebsd.org/ports.git || return 1
    git -C "/usr/ports" fetch --depth 1 origin "${_rp_br}" || return 1
    git -C "/usr/ports" checkout -f FETCH_HEAD || return 1
    return 0
}

# Unlock previously locked NVIDIA kmods only when OSVERSION or repo NVRM changed
unlock_stale_nvidia_kmods() {
    _ub_tag="$1"
    _ub_drv=""
    _ub_kmod=""
    _ub_drm=""

    case "${_ub_tag}" in
        620)
            _ub_drv="nvidia-driver"
            _ub_kmod="nvidia-kmod"
            _ub_drm="$(pkg query '%n' 2>/dev/null | grep -E '^nvidia-drm-[0-9]+-kmod$' | head -n 1 || true)"
            ;;
        580)
            _ub_drv="nvidia-driver-580"
            _ub_kmod="nvidia-kmod-580"
            _ub_drm="$(pkg query '%n' 2>/dev/null | grep -E '^nvidia-drm-[0-9]+-kmod-580$' | head -n 1 || true)"
            ;;
        470)
            _ub_drv="nvidia-driver-470"
            _ub_kmod="nvidia-kmod-470"
            ;;
        *)
            return 0
            ;;
    esac

    _rem_raw="$(pkg rquery '%v' "${_ub_drv}" 2>/dev/null | head -n 1 || true)"
    _exp_nv=""
    if [ -n "${_rem_raw}" ]; then
        _exp_nv="$(extract_nv_ver "${_rem_raw}")"
    else
        _exp_nv="$(get_pkg_nvver "${_ub_drv}")"
    fi

    set -- "${_ub_kmod}"
    if [ -n "${_ub_drm}" ]; then
        set -- "$@" "${_ub_drm}"
    fi

    for _ukp in "$@"; do
        if pkg info -e "${_ukp}" >/dev/null 2>&1; then
            _uk_os="$(get_pkg_osver "${_ukp}")"
            _uk_nv="$(get_pkg_nvver "${_ukp}")"
            if [ "${_uk_os}" != "${KERN_OSVER}" ] \
               || { [ -n "${_exp_nv}" ] && [ "${_uk_nv}" != "${_exp_nv}" ]; }; then
                pkg unlock -y "${_ukp}" >/dev/null 2>&1 || true
            fi
        fi
    done
}

# Dual verification:
#   1. Kernel ABI (FreeBSD_version == uname -K) on drm-*-kmod & nvidia*kmod*
#   2. Exact NVRM version match between userland nvidia-driver* and nvidia*kmod*
#   3. Automatic Git refresh of stale/DVD /usr/ports if PKGVERSION differs
ensure_nvidia_kmods_sync() {
    _ebr="$1"
    _drv_pkg=""
    _kmod_base=""
    _drm_sub=""
    _base_drm=""

    case "${_ebr}" in
        620)
            _drv_pkg="nvidia-driver"
            _kmod_base="nvidia-kmod"
            _drm_sub="$(pkg query '%n' 2>/dev/null | grep -E '^nvidia-drm-[0-9]+-kmod$' | head -n 1 || true)"
            _base_drm="$(pkg query '%n' 2>/dev/null | grep -E '^drm-[0-9]+-kmod$' | head -n 1 || true)"
            ;;
        580)
            _drv_pkg="nvidia-driver-580"
            _kmod_base="nvidia-kmod-580"
            _drm_sub="$(pkg query '%n' 2>/dev/null | grep -E '^nvidia-drm-[0-9]+-kmod-580$' | head -n 1 || true)"
            _base_drm="$(pkg query '%n' 2>/dev/null | grep -E '^drm-[0-9]+-kmod$' | head -n 1 || true)"
            ;;
        470)
            _drv_pkg="nvidia-driver-470"
            _kmod_base="nvidia-kmod-470"
            ;;
        *)
            return 0
            ;;
    esac

    _drv_ver="$(get_pkg_nvver "${_drv_pkg}")"
    if [ -z "${_drv_ver}" ]; then
        KMOD_ABI_STATUS="MISMATCH (${_drv_pkg} not installed)"
        return 1
    fi

    _need_drm_base_build="no"
    if [ -n "${_base_drm}" ]; then
        _bd_os="$(get_pkg_osver "${_base_drm}")"
        if [ -n "${_bd_os}" ] && [ "${_bd_os}" != "${KERN_OSVER}" ]; then
            _need_drm_base_build="yes"
        fi
    fi

    set -- "${_kmod_base}"
    if [ -n "${_drm_sub}" ]; then
        set -- "$@" "${_drm_sub}"
    fi

    _need_nv_build="no"
    _first_nv_orig=""
    for _kp in "$@"; do
        _p_os="$(get_pkg_osver "${_kp}")"
        _p_nv="$(get_pkg_nvver "${_kp}")"
        if [ -z "${_first_nv_orig}" ]; then
            _first_nv_orig="$(pkg query '%o' "${_kp}" 2>/dev/null || true)"
        fi
        if [ "${_p_os}" != "${KERN_OSVER}" ] || [ "${_p_nv}" != "${_drv_ver}" ]; then
            printf '==> Sync check %s: kmod=(NVRM %s, OSVERSION %s) vs target=(NVRM %s, kernel %s)\n' \
                "${_kp}" "${_p_nv:-none}" "${_p_os:-none}" "${_drv_ver}" "${KERN_OSVER}"
            _need_nv_build="yes"
        fi
    done

    if [ "${_need_drm_base_build}" = "no" ] && [ "${_need_nv_build}" = "no" ]; then
        for _kp in "$@"; do
            _k_repo="$(pkg query '%R' "${_kp}" 2>/dev/null || true)"
            if [ "${_k_repo}" = "unknown-repository" ]; then
                pkg lock -y "${_kp}" >/dev/null 2>&1 || true
            fi
        done
        _ram_nv="$(sysctl -n hw.nvidia.version 2>/dev/null \
            | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+(\.[0-9]+)?$/) { print $i; exit } }' || true)"
        if [ -n "${_ram_nv}" ] && [ "${_ram_nv}" != "${_drv_ver}" ]; then
            KMOD_ABI_STATUS="aligned (${_drv_ver} / ${KERN_OSVER}; reboot required, RAM=${_ram_nv})"
        else
            KMOD_ABI_STATUS="aligned (NVRM ${_drv_ver} / kernel ${KERN_OSVER})"
        fi
        return 0
    fi

    if ! prepare_kernel_src "${KERN_OSVER}"; then
        KMOD_ABI_STATUS="MISMATCH (missing /usr/src for ${KERN_OSVER})"
        return 1
    fi

    install_packages "git"
    _pbr="$(detect_ports_git_branch)"

    # Ensure /usr/ports exists and matches target NVRM version (replaces stale DVD tree)
    _tree_nv=""
    if [ -n "${_first_nv_orig}" ]; then
        _tree_nv="$(get_port_nvver "${_first_nv_orig}")"
    fi
    if [ ! -f "/usr/ports/Mk/bsd.port.mk" ] \
       || { [ "${_need_nv_build}" = "yes" ] && [ "${_tree_nv}" != "${_drv_ver}" ]; }; then
        if ! refresh_ports_tree "${_pbr}"; then
            KMOD_ABI_STATUS="MISMATCH (/usr/ports Git sync failed)"
            return 1
        fi
    fi

    if [ "${_need_drm_base_build}" = "yes" ] && [ -n "${_base_drm}" ]; then
        _bd_orig="$(pkg query '%o' "${_base_drm}" 2>/dev/null || true)"
        if [ -z "${_bd_orig}" ] || [ ! -f "/usr/ports/${_bd_orig}/Makefile" ]; then
            KMOD_ABI_STATUS="MISMATCH (missing port ${_bd_orig:-drm-kmod})"
            return 1
        fi
        printf '==> Rebuilding %s (%s) against kernel %s...\n' "${_base_drm}" "${_bd_orig}" "${KERN_OSVER}"
        pkg unlock -y "${_base_drm}" >/dev/null 2>&1 || true
        if ! ( cd "/usr/ports/${_bd_orig}" \
            && make -DBATCH clean build \
            && make -DBATCH deinstall install clean ); then
            KMOD_ABI_STATUS="MISMATCH (build failed on ${_base_drm})"
            return 1
        fi
        pkg lock -y "${_base_drm}" >/dev/null 2>&1 || true
    fi

    # Handle rare mirror-sync lag where Git ports bumped NVRM ahead of pkg mirror
    if [ "${_need_nv_build}" = "yes" ] && [ -n "${_first_nv_orig}" ]; then
        _tree_nv="$(get_port_nvver "${_first_nv_orig}")"
        if [ -n "${_tree_nv}" ] && [ "${_tree_nv}" != "${_drv_ver}" ]; then
            _drv_orig="$(pkg query '%o' "${_drv_pkg}" 2>/dev/null || true)"
            if [ -n "${_drv_orig}" ] && [ -f "/usr/ports/${_drv_orig}/Makefile" ] \
               && [ "$(get_port_nvver "${_drv_orig}")" = "${_tree_nv}" ]; then
                printf '==> Aligning %s (%s) to ports NVRM %s...\n' "${_drv_pkg}" "${_drv_orig}" "${_tree_nv}"
                pkg unlock -y "${_drv_pkg}" >/dev/null 2>&1 || true
                if ! ( cd "/usr/ports/${_drv_orig}" \
                    && make -DBATCH clean build \
                    && make -DBATCH deinstall install clean ); then
                    KMOD_ABI_STATUS="MISMATCH (driver align failed: ${_drv_ver} vs ${_tree_nv})"
                    return 1
                fi
                _drv_ver="$(get_pkg_nvver "${_drv_pkg}")"
            else
                KMOD_ABI_STATUS="MISMATCH (ports NVRM ${_tree_nv} != driver ${_drv_ver})"
                return 1
            fi
        fi
    fi

    for _kp in "$@"; do
        _p_os="$(get_pkg_osver "${_kp}")"
        _p_nv="$(get_pkg_nvver "${_kp}")"
        if [ "${_p_os}" != "${KERN_OSVER}" ] || [ "${_p_nv}" != "${_drv_ver}" ]; then
            _orig="$(pkg query '%o' "${_kp}" 2>/dev/null || true)"
            if [ -z "${_orig}" ] || [ ! -f "/usr/ports/${_orig}/Makefile" ]; then
                KMOD_ABI_STATUS="MISMATCH (missing port ${_orig:-unknown})"
                return 1
            fi
            _port_nv="$(get_port_nvver "${_orig}")"
            if [ "${_port_nv}" != "${_drv_ver}" ]; then
                KMOD_ABI_STATUS="MISMATCH (${_orig} is ${_port_nv:-none}, expected ${_drv_ver})"
                return 1
            fi
            printf '==> Building %s (%s) [NVRM %s / kernel %s]...\n' \
                "${_kp}" "${_orig}" "${_drv_ver}" "${KERN_OSVER}"
            pkg unlock -y "${_kp}" >/dev/null 2>&1 || true
            if ! ( cd "/usr/ports/${_orig}" \
                && make -DBATCH clean build \
                && make -DBATCH deinstall install clean ); then
                KMOD_ABI_STATUS="MISMATCH (build failed on ${_kp})"
                return 1
            fi
            pkg lock -y "${_kp}" >/dev/null 2>&1 || true
        fi
    done

    # Strict post-build verification of both OSVERSION and NVRM version
    for _kp in "$@"; do
        _v_os="$(get_pkg_osver "${_kp}")"
        _v_nv="$(get_pkg_nvver "${_kp}")"
        if [ "${_v_os}" != "${KERN_OSVER}" ] || [ "${_v_nv}" != "${_drv_ver}" ]; then
            KMOD_ABI_STATUS="MISMATCH (post-check ${_kp}: ${_v_nv}/${_v_os})"
            return 1
        fi
    done

    KMOD_ABI_STATUS="rebuilt & locked (NVRM ${_drv_ver} / kernel ${KERN_OSVER})"
    return 0
}

cleanup_nvidia_branches() {
    _br="$1"
    _rx=""
    case "${_br}" in
        620) _rx='^(linux-)?nvidia-.*-(580|470|390)$' ;;
        580) _rx='^(linux-)?nvidia-(driver|kmod|libs|drm-kmod|drm-[0-9]+-kmod|drm-latest-kmod)$|^(linux-)?nvidia-.*-(470|390)$' ;;
        470) _rx='^(linux-)?nvidia-(driver|kmod|libs|drm-kmod|drm-[0-9]+-kmod|drm-latest-kmod)$|^(linux-)?nvidia-.*-(580|390)$' ;;
        *)   return 0 ;;
    esac
    pkg query '%n' 2>/dev/null | grep -E "${_rx}" | while IFS= read -r _op; do
        if [ -n "${_op}" ]; then
            pkg unlock -y "${_op}" >/dev/null 2>&1 || true
            env ASSUME_ALWAYS_YES="yes" pkg delete -fy "${_op}" >/dev/null 2>&1 || true
        fi
    done || true
}

install_nvidia_top_pkg() {
    _top_pkg="$1"
    _nb_tag="$2"
    unlock_stale_nvidia_kmods "${_nb_tag}"

    if ! env ASSUME_ALWAYS_YES="yes" pkg install -y "${_top_pkg}" "nvidia-settings"; then
        if [ "${_nb_tag}" = "620" ]; then
            pkg unlock -y "nvidia-kmod" >/dev/null 2>&1 || true
            _dsub="$(pkg query '%n' 2>/dev/null | grep -E '^nvidia-drm-[0-9]+-kmod$' | head -n 1 || true)"
        elif [ "${_nb_tag}" = "580" ]; then
            pkg unlock -y "nvidia-kmod-580" >/dev/null 2>&1 || true
            _dsub="$(pkg query '%n' 2>/dev/null | grep -E '^nvidia-drm-[0-9]+-kmod-580$' | head -n 1 || true)"
        else
            pkg unlock -y "nvidia-kmod-470" >/dev/null 2>&1 || true
            _dsub=""
        fi
        if [ -n "${_dsub}" ]; then
            pkg unlock -y "${_dsub}" >/dev/null 2>&1 || true
        fi
        install_packages "${_top_pkg}" "nvidia-settings"
    fi
}

write_xorg_nvidia_conf() {
    rm -f "/usr/local/etc/X11/xorg.conf.d/10-amdgpu.conf"
    rm -f "/usr/local/etc/X11/xorg.conf.d/20-nvidia.conf"
    {
        printf 'Section "Device"\n'
        printf '    Identifier     "NVIDIA Card"\n'
        printf '    Driver         "nvidia"\n'
        printf '    Option         "ModeValidation" "NoMaxResolutionCheck"\n'
        printf 'EndSection\n'
    } | write_file_atomic "/usr/local/etc/X11/xorg.conf.d/10-nvidia.conf" "0644" "root:wheel"
}

set_l10n() {
    VT_KEYMAP="$1"; XKB_LAYOUT="$2"; XKB_VARIANT="$3"; SUGGESTED_LOCALE="$4"
}

map_keymap_to_l10n() {
    _kb="${1%.kbd}"
    case "${_kb}" in
        ch-fr*|ch.fr*)     set_l10n "${_kb}.kbd" "ch" "fr" "fr_CH.UTF-8" ;;
        ch|ch.*|ch_*)      set_l10n "${_kb}.kbd" "ch" ""   "de_CH.UTF-8" ;;
        fr|fr.*|fr_*|fr-*) set_l10n "${_kb}.kbd" "fr" ""   "fr_FR.UTF-8" ;;
        be|be.*|be_*)      set_l10n "${_kb}.kbd" "be" ""   "fr_BE.UTF-8" ;;
        ca-fr*|ca.fr*)     set_l10n "${_kb}.kbd" "ca" "fr" "fr_CA.UTF-8" ;;
        us|us.*|us_*|"")   set_l10n "us.kbd"     "us" ""   "en_US.UTF-8" ;;
        *)                 set_l10n "${_kb}.kbd" "us" ""   "en_US.UTF-8" ;;
    esac
}

probe_intel_igpu() {
    pciconf -lv 2>/dev/null | awk '
        BEGIN { ok = 0 }
        /^[^[:space:]]/ {
            d = 0; g = 0
            for (i = 1; i <= NF; i++) {
                f = tolower($i)
                if (f ~ /^class=0x03/) d = 1
                if (f == "vendor=0x8086") g = 1
                if (f ~ /^chip=0x[0-9a-f][0-9a-f][0-9a-f][0-9a-f]8086$/) g = 1
            }
            if (d && g) { ok = 1; exit }
        }
        END { exit (ok ? 0 : 1) }
    '
}

probe_nvidia_pci() {
    pciconf -lv 2>/dev/null | awk '
        BEGIN { in_nv = 0; hex = ""; nm = "" }
        /^[^[:space:]]/ {
            if (in_nv && hex != "") { print hex "|" nm; exit }
            in_nv = 0; d = 0; nv = 0; hex = ""; nm = ""
            for (i = 1; i <= NF; i++) {
                f = tolower($i)
                if (f ~ /^class=0x03/) d = 1
                else if (f == "vendor=0x10de") nv = 1
                else if (f ~ /^device=0x[0-9a-f]+$/) hex = substr(f, 10)
                else if (f ~ /^chip=0x[0-9a-f][0-9a-f][0-9a-f][0-9a-f]10de$/) {
                    nv = 1; hex = substr(f, 8, 4)
                }
            }
            if (d && nv) in_nv = 1
            next
        }
        in_nv && /^[[:space:]]*device[[:space:]]*=/ {
            v = $0
            sub(/^[^\047]*\047/, "", v)
            sub(/\047[^\047]*$/, "", v)
            nm = v
        }
        END { if (in_nv && hex != "") print hex "|" nm }
    '
}

set_nv_profile() {
    NVIDIA_ARCH="$1"; NVIDIA_BRANCH="$2"; DETECTED_GPU="$3"
}

classify_nvidia_gpu() {
    _hex="$1"
    _desc="$2"
    _up="$(printf '%s\n' "${_desc}" | tr '[:lower:]' '[:upper:]')"

    NVIDIA_PCI_ID="0x${_hex}"
    if [ -n "${_desc}" ]; then
        NVIDIA_MODEL="${_desc}"
    else
        NVIDIA_MODEL="Unlisted NVIDIA GPU (0x${_hex})"
    fi

    case "${_up}" in
        GB1*|GB2*) set_nv_profile "Blackwell"    "620" "nvidia_620"; return 0 ;;
        GH1*)      set_nv_profile "Hopper"       "620" "nvidia_620"; return 0 ;;
        AD1*)      set_nv_profile "Ada Lovelace" "620" "nvidia_620"; return 0 ;;
        GA1*)      set_nv_profile "Ampere"       "620" "nvidia_620"; return 0 ;;
        TU1*)      set_nv_profile "Turing"       "580" "nvidia_580"; return 0 ;;
        GV1*)      set_nv_profile "Volta"        "580" "nvidia_580"; return 0 ;;
        GP1*)      set_nv_profile "Pascal"       "580" "nvidia_580"; return 0 ;;
        GM1*|GM2*) set_nv_profile "Maxwell"      "580" "nvidia_580"; return 0 ;;
        GK1*|GK2*) set_nv_profile "Kepler"       "470" "nvidia_470"; return 0 ;;
        GF1*|GT2*|G9*|G8*|C7*|MCP*|NV[0-9]*)
            set_nv_profile "Pre-Kepler Legacy" "unsupported" "scfb"
            return 0
            ;;
    esac

    case "${_up}" in
        *"RTX PRO "*|*" ADA "*|*"ADA GENERATION"*|*"RTX A"[0-9]*)
            set_nv_profile "Ampere/Ada/Blackwell" "620" "nvidia_620"; return 0 ;;
        *"GEFORCE RTX 50"*|*"GEFORCE RTX 40"*|*"GEFORCE RTX 30"*)
            set_nv_profile "Ampere/Ada/Blackwell" "620" "nvidia_620"; return 0 ;;
        *" L40"*|*" L4 "*|*" A100"*|*" H100"*|*" H200"*)
            set_nv_profile "Ampere/Ada/Hopper" "620" "nvidia_620"; return 0 ;;
        *"QUADRO RTX "*|*"TITAN RTX"*|*"QUADRO T"[0-9]*|*"TESLA T4"*)
            set_nv_profile "Turing" "580" "nvidia_580"; return 0 ;;
        *"NVIDIA T"[1456][0-9][0-9]*|*"GEFORCE RTX 20"*|*"GEFORCE GTX 16"*)
            set_nv_profile "Turing" "580" "nvidia_580"; return 0 ;;
        *"QUADRO GV100"*|*"TITAN V"*|*"TESLA V100"*|*"QUADRO P"[0-9]*)
            set_nv_profile "Pascal/Volta" "580" "nvidia_580"; return 0 ;;
        *"TESLA P"[0-9]*|*"TITAN XP"*|*"TITAN X"*|*"GEFORCE GTX 10"*|*"GEFORCE GT 10"*)
            set_nv_profile "Pascal" "580" "nvidia_580"; return 0 ;;
        *"QUADRO M"[0-9]*|*"QUADRO K620"*|*"QUADRO K1200"*|*"QUADRO K2200"*)
            set_nv_profile "Maxwell" "580" "nvidia_580"; return 0 ;;
        *"GEFORCE GTX 9"*|*"GEFORCE GTX 750"*|*"GEFORCE GTX 745"*|*"GEFORCE MX"[1-5]*)
            set_nv_profile "Maxwell/Pascal" "580" "nvidia_580"; return 0 ;;
        *"QUADRO K"[0-9]*|*"TESLA K"[0-9]*|*"GEFORCE GTX 7"[678][0-9]*)
            set_nv_profile "Kepler" "470" "nvidia_470"; return 0 ;;
        *"GEFORCE GTX 6"[0-9][0-9]*|*"GEFORCE GT 7"[1234][0-9]*|*"GEFORCE GT 6"[34][0-9]*)
            set_nv_profile "Kepler" "470" "nvidia_470"; return 0 ;;
    esac

    case "${_hex}" in
        [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
            _id="$(( 0x${_hex} ))"
            if [ "${_id}" -ge 8576 ] && [ "${_id}" -le 8703 ]; then
                set_nv_profile "Turing (PCI ID)" "580" "nvidia_580"
            elif [ "${_id}" -ge 8320 ]; then
                set_nv_profile "Ampere/Ada/Blackwell (PCI ID)" "620" "nvidia_620"
            elif [ "${_id}" -ge 7680 ] && [ "${_id}" -le 8191 ]; then
                set_nv_profile "Turing (PCI ID)" "580" "nvidia_580"
            elif [ "${_id}" -ge 4928 ] && [ "${_id}" -le 7679 ]; then
                set_nv_profile "Maxwell/Pascal/Volta (PCI ID)" "580" "nvidia_580"
            elif { [ "${_id}" -ge 4032 ] && [ "${_id}" -le 4159 ]; } \
              || { [ "${_id}" -ge 4480 ] && [ "${_id}" -le 4607 ]; } \
              || { [ "${_id}" -ge 4736 ] && [ "${_id}" -le 4799 ]; }; then
                set_nv_profile "Kepler (PCI ID)" "470" "nvidia_470"
            elif [ "${_id}" -lt 4032 ]; then
                set_nv_profile "Pre-Kepler Legacy" "unsupported" "scfb"
            else
                set_nv_profile "Modern NVIDIA (PCI ID)" "620" "nvidia_620"
            fi
            ;;
        *)
            set_nv_profile "Unknown NVIDIA" "580" "nvidia_580"
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Module 1: Preflight checks (TTY, root, kernel OSVERSION, VM/CPU, pkg)
# ------------------------------------------------------------------------------
mod_preflight() {
    if [ "$(id -u)" -ne 0 ]; then
        printf 'Error: This script must be executed as root.\n' >&2
        exit 1
    fi
    if [ ! -t 0 ] || [ ! -t 1 ]; then
        printf 'Error: Interactive TTY required.\n' >&2
        exit 1
    fi

    KERN_OSVER="$(uname -K)"
    VM_GUEST="$(sysctl -n kern.vm_guest 2>/dev/null || printf 'none')"
    _cpu="$(sysctl -n hw.model 2>/dev/null || true)"
    case "${_cpu}" in
        *AMD*|*amd*)     CPU_VENDOR="amd" ;;
        *Intel*|*intel*) CPU_VENDOR="intel" ;;
        *)               CPU_VENDOR="unknown" ;;
    esac

    _msg="This utility configures a FreeBSD 15.x / 16 workstation:\n"
    _msg="${_msg}- Primary user (UID 1000/1001) & hardware groups\n"
    _msg="${_msg}- Keyboard & locale (login.conf, X11, SDDM Breeze & Wayland)\n"
    _msg="${_msg}- GPU routing (NVIDIA 620/580/470 + OSVERSION & NVRM sync)\n"
    _msg="${_msg}- KWin Wayland cursor fix, Plasma 6 / XFCE / MATE\n"
    _msg="${_msg}- Sysctl tuning, Rocky Linux 9, PipeWire, CUPS/FUSE & apps\n\n"
    _msg="${_msg}Running kernel OSVERSION: ${KERN_OSVER}. Proceed?"

    if ! bsddialog --backtitle "${BACKTITLE}" \
        --title "Disclaimer" --yesno "${_msg}" 0 0; then
        clear
        printf 'Installation cancelled by operator.\n'
        exit 0
    fi

    _cur_host="$(sysrc -n hostname 2>/dev/null || true)"
    if [ -z "${_cur_host}" ]; then
        if _nh="$(tui_capture --title "System Hostname" \
            --inputbox "Enter a system hostname:" 0 0 "freebsd-ws.local")"; then
            if [ -n "${_nh}" ]; then
                sysrc hostname="${_nh}" >/dev/null
                hostname "${_nh}"
            fi
        fi
    fi

    if ! pkg -N >/dev/null 2>&1; then
        clear
        printf 'Bootstrapping pkg(8)...\n'
        env ASSUME_ALWAYS_YES="yes" pkg bootstrap -f
    fi
    configure_kmods_repo_priority
    env ASSUME_ALWAYS_YES="yes" pkg update -q
}

# ------------------------------------------------------------------------------
# Module 2: Discover primary user (UID 1000 or 1001) and confirm via bsddialog
# ------------------------------------------------------------------------------
mod_detect_and_confirm_user() {
    _fu=""; _fuid=""; _fhome=""
    for _uid in 1000 1001; do
        if _pw="$(pw usershow -u "${_uid}" 2>/dev/null)"; then
            _un="$(printf '%s\n' "${_pw}" | cut -d: -f1)"
            _uh="$(printf '%s\n' "${_pw}" | cut -d: -f9)"
            _us="$(printf '%s\n' "${_pw}" | cut -d: -f10)"
            if [ -n "${_un}" ] && [ "${_un}" != "nobody" ] \
               && [ "${_us}" != "/usr/sbin/nologin" ]; then
                _fu="${_un}"; _fuid="${_uid}"; _fhome="${_uh}"
                break
            fi
        fi
    done

    if [ -n "${_fu}" ]; then
        _umsg="Detected primary installation user:\n\n"
        _umsg="${_umsg}- Username : ${_fu}\n"
        _umsg="${_umsg}- UID      : ${_fuid}\n"
        _umsg="${_umsg}- Home     : ${_fhome}\n\n"
        _umsg="${_umsg}Use this account for workstation setup?"
        if bsddialog --backtitle "${BACKTITLE}" \
            --title "Primary User Confirmation" --yesno "${_umsg}" 0 0; then
            TARGET_USER="${_fu}"
        fi
    fi

    while [ -z "${TARGET_USER}" ]; do
        if ! _mu="$(tui_capture --title "Select Workstation User" \
            --inputbox "Enter username (created if missing):" 0 0 "${_fu}")"; then
            clear
            printf 'User selection cancelled.\n'
            exit 0
        fi
        if [ -z "${_mu}" ] || [ "${_mu}" = "root" ] || [ "${_mu}" = "nobody" ]; then
            bsddialog --backtitle "${BACKTITLE}" --title "Invalid Account" \
                --msgbox "Please specify a standard non-root account." 0 0
            continue
        fi
        if pw usershow -n "${_mu}" >/dev/null 2>&1; then
            TARGET_USER="${_mu}"
        elif bsddialog --backtitle "${BACKTITLE}" --title "Create User Account" \
            --yesno "User '${_mu}' does not exist. Create it now?" 0 0; then
            _upw="$(tui_capture --title "Password for ${_mu}" --insecure \
                --passwordbox "Enter password (empty to lock):" 0 0 || true)"
            if [ -n "${_upw}" ]; then
                printf '%s::::::Workstation User:/home/%s:/bin/sh:%s\n' \
                    "${_mu}" "${_mu}" "${_upw}" | adduser -w yes -f -
            else
                printf '%s::::::Workstation User:/home/%s:/bin/sh:\n' \
                    "${_mu}" "${_mu}" | adduser -w no -f -
            fi
            _upw=""
            TARGET_USER="${_mu}"
        fi
    done

    _tpw="$(pw usershow -n "${TARGET_USER}")"
    TARGET_UID="$(printf '%s\n' "${_tpw}" | cut -d: -f3)"
    TARGET_GID="$(printf '%s\n' "${_tpw}" | cut -d: -f4)"
    TARGET_HOME="$(printf '%s\n' "${_tpw}" | cut -d: -f9)"
}

# ------------------------------------------------------------------------------
# Module 3: Detect installation keymap, deduce locale, and confirm via bsddialog
# ------------------------------------------------------------------------------
mod_detect_and_confirm_l10n() {
    _rckm="$(sysrc -n keymap 2>/dev/null || true)"
    _keep="no"

    if [ -n "${_rckm}" ] && [ "${_rckm}" != "NO" ]; then
        map_keymap_to_l10n "${_rckm}"
        _vd="${XKB_VARIANT:-none}"
        _kmsg="Detected installation console keymap:\n\n"
        _kmsg="${_kmsg}- Console keymap : ${VT_KEYMAP}\n"
        _kmsg="${_kmsg}- X11 / Wayland  : ${XKB_LAYOUT} (variant: ${_vd})\n"
        _kmsg="${_kmsg}- Deduced locale : ${SUGGESTED_LOCALE}\n\n"
        _kmsg="${_kmsg}Keep this keyboard layout?"
        if bsddialog --backtitle "${BACKTITLE}" \
            --title "Keyboard Layout Detection" --yesno "${_kmsg}" 0 0; then
            _keep="yes"
        fi
    fi

    if [ "${_keep}" = "no" ]; then
        if ! _skm="$(tui_capture --title "Keyboard Layout Selection" \
            --default-item "ch-fr.kbd" \
            --menu "Select the workstation keyboard layout:" 0 0 0 \
            "ch-fr.kbd" "Swiss French (XKB: ch/fr -> fr_CH.UTF-8)" \
            "fr.kbd"    "French AZERTY (XKB: fr   -> fr_FR.UTF-8)" \
            "ch.kbd"    "Swiss German (XKB: ch    -> de_CH.UTF-8)" \
            "be.kbd"    "Belgian AZERTY (XKB: be  -> fr_BE.UTF-8)" \
            "us.kbd"    "US English (XKB: us      -> en_US.UTF-8)")"; then
            clear
            printf 'Keyboard selection cancelled.\n'
            exit 0
        fi
        map_keymap_to_l10n "${_skm}"
    fi

    if ! LOCALE_CHOICE="$(tui_capture \
        --title "System Language & Locale (/etc/login.conf)" \
        --default-item "${SUGGESTED_LOCALE}" \
        --menu "Keymap '${VT_KEYMAP}' -> '${SUGGESTED_LOCALE}'. Confirm locale:" 0 0 0 \
        "fr_CH.UTF-8" "French - Switzerland (UTF-8)" \
        "fr_FR.UTF-8" "French - France (UTF-8)" \
        "de_CH.UTF-8" "German - Switzerland (UTF-8)" \
        "fr_BE.UTF-8" "French - Belgium (UTF-8)" \
        "fr_CA.UTF-8" "French - Canada (UTF-8)" \
        "en_US.UTF-8" "English - United States (UTF-8)" \
        "C.UTF-8"     "POSIX Default (C.UTF-8)")"; then
        clear
        printf 'Locale selection cancelled.\n'
        exit 0
    fi
}

# ------------------------------------------------------------------------------
# Module 4: Hardware GPU autodetection (NVIDIA, Hybrid Optimus, AMD, Intel, VM)
# ------------------------------------------------------------------------------
mod_detect_gpu() {
    if probe_intel_igpu; then
        HAS_INTEL_IGPU="yes"
    fi

    _nv_rec="$(probe_nvidia_pci || true)"
    if [ -n "${_nv_rec}" ]; then
        classify_nvidia_gpu "${_nv_rec%%|*}" "${_nv_rec#*|}"
        if [ "${HAS_INTEL_IGPU}" = "yes" ]; then
            if [ "${NVIDIA_BRANCH}" = "620" ] || [ "${NVIDIA_BRANCH}" = "580" ]; then
                DETECTED_GPU="hybrid_intel_nvidia"
            fi
        fi
        return 0
    fi

    _pci_all="$(pciconf -lv 2>/dev/null || true)"
    _fw_all="$(fwget -nq 2>/dev/null || true)"

    if printf '%s\n' "${_pci_all}" | grep -qi "VirtualBox"; then
        DETECTED_GPU="vbox"
    elif printf '%s\n' "${_pci_all}" | grep -qi "VMware"; then
        DETECTED_GPU="vmware"
    elif printf '%s\n' "${_fw_all}" | grep -qi "gpu-firmware-amd"; then
        DETECTED_GPU="amd"
    elif printf '%s\n' "${_fw_all}" | grep -qi "gpu-firmware-intel"; then
        DETECTED_GPU="intel"
    elif printf '%s\n' "${_pci_all}" | grep -qi "AMD/ATI"; then
        DETECTED_GPU="amd"
    elif [ "${HAS_INTEL_IGPU}" = "yes" ]; then
        DETECTED_GPU="intel"
    else
        DETECTED_GPU="scfb"
    fi
}

# ------------------------------------------------------------------------------
# Module 5: Operator TUI menus (GPU, Desktop Environment, SDDM, Modules, Audio)
# ------------------------------------------------------------------------------
mod_collect_desktop_choices() {
    if [ -n "${NVIDIA_PCI_ID}" ]; then
        _gp="NVIDIA: ${NVIDIA_MODEL} (${NVIDIA_PCI_ID} / ${NVIDIA_ARCH})\n"
        _gp="${_gp}Intel iGPU: ${HAS_INTEL_IGPU} | Recommended: ${DETECTED_GPU}"
    else
        _gp="Autodetected: ${DETECTED_GPU} (VM: ${VM_GUEST}). Select GPU driver:"
    fi

    _f_620="$(radio_flag nvidia_620)"
    _f_580="$(radio_flag nvidia_580)"
    _f_470="$(radio_flag nvidia_470)"
    _f_hyb="$(radio_flag hybrid_intel_nvidia)"
    _f_amd="$(radio_flag amd)"
    _f_int="$(radio_flag intel)"
    _f_vbx="$(radio_flag vbox)"
    _f_vmw="$(radio_flag vmware)"
    _f_scf="$(radio_flag scfb)"

    if ! GPU_CHOICE="$(tui_capture --title "Graphics Driver Selection" \
        --radiolist "${_gp}" 0 0 0 \
        "nvidia_620"          "NVIDIA 620 DRM/Wayland (Ampere / Ada / Blackwell)"    "${_f_620}" \
        "nvidia_580"          "NVIDIA 580 LTS DRM/Wayland (Turing / Pascal / Max)"   "${_f_580}" \
        "nvidia_470"          "NVIDIA 470 Legacy X11 (Kepler GK1xx / GK2xx)"         "${_f_470}" \
        "hybrid_intel_nvidia" "Hybrid Intel + NVIDIA PRIME (Notebook / HP Z2 Mini)"  "${_f_hyb}" \
        "amd"                 "AMD KMS + TearFree (RX 550 Polaris / Vega / RDNA)"    "${_f_amd}" \
        "intel"               "Intel KMS (drm-kmod + i915kms + VA-API)"              "${_f_int}" \
        "radeon"              "AMD Legacy KMS (drm-kmod + radeonkms)"                "off" \
        "vbox"                "VirtualBox Guest (virtualbox-ose-additions-72)"       "${_f_vbx}" \
        "vmware"              "VMware Guest (xf86-video-vmware + open-vm-tools)"     "${_f_vmw}" \
        "scfb"                "UEFI Framebuffer Fallback (xf86-video-scfb)"          "${_f_scf}")"; then
        clear
        printf 'GPU selection cancelled.\n'
        exit 0
    fi
    if [ -z "${GPU_CHOICE}" ]; then
        GPU_CHOICE="${DETECTED_GPU}"
    fi

    if ! DE_CHOICES="$(tui_capture --title "Desktop Environment Selection" \
        --checklist "Select one or more desktop environments:" 0 0 0 \
        "plasma6" "KDE Plasma 6 (plasma6-plasma + konsole + dolphin)" "on" \
        "xfce"    "XFCE Desktop (xfce)"                               "off" \
        "mate"    "MATE Desktop (mate)"                               "off")"; then
        clear
        printf 'Desktop selection cancelled.\n'
        exit 0
    fi
    if [ -z "${DE_CHOICES}" ]; then
        DE_CHOICES="plasma6"
    fi

    if ! DM_CHOICE="$(tui_capture --title "Display Manager" \
        --default-item "sddm" \
        --menu "Choose how the graphical session starts at boot:" 0 0 0 \
        "sddm" "SDDM Graphical Login Screen (Breeze + XKB configured)" \
        "none" "Console TTY Login (startx / manual launch)")"; then
        clear
        printf 'Display manager selection cancelled.\n'
        exit 0
    fi

    _hw_def="on"
    if [ "${VM_GUEST}" != "none" ]; then
        _hw_def="off"
    fi

    if ! EXTRA_CHOICES="$(tui_capture --title "Workstation Modules" \
        --checklist "Select workstation subsystems to configure:" 0 0 0 \
        "opt_tuning"   "Desktop sysctl tuning, silent boot & procfs/fdescfs" "${_hw_def}" \
        "opt_ucode"    "CPU microcode & thermal sensor (${CPU_VENDOR})"      "${_hw_def}" \
        "opt_linux"    "Linux binary compatibility (Rocky Linux 9 / rl9)"    "on" \
        "opt_utils"    "CLI utilities & SMART disk monitor (git, btop...)"   "on" \
        "opt_audio"    "PipeWire + WirePlumber + Pavucontrol audio stack"    "on" \
        "opt_cups"     "CUPS printing, FUSE (NTFS/exFAT) & USB devfs rules"  "on" \
        "opt_xwayland" "Xwayland compatibility layer (xwayland)"             "on" \
        "opt_media"    "Multimedia & apps (Firefox, VLC, MPV, FFmpeg)"       "on" \
        "opt_vbox"     "VirtualBox 7.2 Host hypervisor (virtualbox-ose-72)"  "off")"; then
        clear
        printf 'Module selection cancelled.\n'
        exit 0
    fi

    case "${EXTRA_CHOICES}" in
        *"opt_audio"*)
            if [ -r "/dev/sndstat" ]; then
                TMP_WORK_FILE="/tmp/sndstat.menu.$$"
                awk '
                    /^pcm[0-9]+:/ {
                        u = $1; sub(/^pcm/, "", u); sub(/:$/, "", u)
                        d = $0; gsub(/[<>]/, "", d)
                        if (length(d) > 56) d = substr(d, 1, 53) "..."
                        print u "|" d
                    }
                ' "/dev/sndstat" > "${TMP_WORK_FILE}"
                set -- "keep" "Keep current FreeBSD automatic default output"
                _pc=0
                while IFS='|' read -r _un _ud; do
                    if [ -n "${_un}" ]; then
                        set -- "$@" "${_un}" "${_ud}"
                        _pc="$(( _pc + 1 ))"
                    fi
                done < "${TMP_WORK_FILE}"
                rm -f "${TMP_WORK_FILE}"
                TMP_WORK_FILE=""
                if [ "${_pc}" -gt 1 ]; then
                    AUDIO_UNIT_CHOICE="$(tui_capture \
                        --title "Default Audio Output (/dev/sndstat)" \
                        --default-item "keep" \
                        --menu "Select hw.snd.default_unit:" 0 0 0 \
                        "$@" || printf 'keep')"
                fi
            fi
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Module 6: System tuning, silent boot, CPU microcode, Linuxulator, CLI tools
# ------------------------------------------------------------------------------
mod_apply_system_base() {
    case "${EXTRA_CHOICES}" in
        *"opt_tuning"*)
            set_loader_kv "boot_mute" "YES"
            set_loader_kv "autoboot_delay" "3"
            sysrc rc_startmsgs="NO" >/dev/null
            set_sysctl_kv "kern.sched.preempt_thresh" "224"
            set_sysctl_kv "kern.ipc.shm_allow_removed" "1"
            set_sysctl_kv "net.local.stream.recvspace" "65536"
            set_sysctl_kv "net.local.stream.sendspace" "65536"
            set_sysctl_kv "vfs.usermount" "1"
            ensure_fstab_mount "proc" "/proc" "procfs" "rw"
            ensure_fstab_mount "fdesc" "/dev/fd" "fdescfs" "rw"
            ;;
    esac

    case "${EXTRA_CHOICES}" in
        *"opt_ucode"*)
            if [ "${VM_GUEST}" = "none" ]; then
                install_packages "cpu-microcode"
                set_loader_kv "cpu_microcode_load" "YES"
                sysrc microcode_update_enable="YES" >/dev/null
                if [ "${CPU_VENDOR}" = "amd" ]; then
                    set_loader_kv "cpu_microcode_name" "/boot/firmware/amd-ucode.bin"
                    sysrc kld_list+="amdtemp" >/dev/null
                elif [ "${CPU_VENDOR}" = "intel" ]; then
                    set_loader_kv "cpu_microcode_name" "/boot/firmware/intel-ucode.bin"
                    sysrc kld_list+="coretemp" >/dev/null
                fi
            fi
            ;;
    esac

    case "${EXTRA_CHOICES}" in
        *"opt_linux"*)
            sysrc linux_enable="YES" >/dev/null
            sysrc linux_mounts_enable="YES" >/dev/null
            service linux start >/dev/null 2>&1 || true
            install_packages "linux-rl9"
            ;;
    esac

    case "${EXTRA_CHOICES}" in
        *"opt_utils"*)
            install_checked_packages "unzip" "libzip" "wget" "git" \
                "htop" "btop" "fastfetch" "python3" "ImageMagick7" "smartmontools"
            if [ "${VM_GUEST}" = "none" ] && [ -f "/usr/local/etc/smartd.conf.sample" ]; then
                if [ ! -f "/usr/local/etc/smartd.conf" ]; then
                    cp "/usr/local/etc/smartd.conf.sample" "/usr/local/etc/smartd.conf"
                fi
                sysrc smartd_enable="YES" >/dev/null
                service smartd restart >/dev/null 2>&1 || true
            fi
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Module 7: GPU driver installation + NVIDIA OSVERSION & NVRM sync guard
# ------------------------------------------------------------------------------
configure_nvidia_drm_branch() {
    _nb="$1"
    _lnv="$2"
    cleanup_nvidia_branches "${_nb}"

    if [ "${_nb}" = "620" ]; then
        install_nvidia_top_pkg "nvidia-drm-kmod" "620"
        if [ "${_lnv}" = "yes" ]; then
            install_checked_packages "libc6-shim" "linux-nvidia-libs"
        fi
    else
        install_nvidia_top_pkg "nvidia-drm-kmod-580" "580"
        if [ "${_lnv}" = "yes" ]; then
            install_checked_packages "libc6-shim" "linux-nvidia-libs-580"
        fi
    fi

    install_checked_packages "nvidia-xconfig" "libva-utils"
    del_loader_key "hw.nvidiadrm.fbdev"
    set_loader_kv "hw.nvidiadrm.modeset" "1"

    sysrc kld_list-="nvidia-modeset" >/dev/null 2>&1 || true
    sysrc kld_list-="nvidia" >/dev/null 2>&1 || true

    if ensure_nvidia_kmods_sync "${_nb}"; then
        sysrc kld_list+="nvidia-drm" >/dev/null
    else
        sysrc kld_list-="nvidia-drm" >/dev/null 2>&1 || true
        DM_CHOICE="none"
    fi
}

mod_apply_gpu() {
    _lnv="no"
    case "${EXTRA_CHOICES}" in *"opt_linux"*) _lnv="yes" ;; esac

    case "${GPU_CHOICE}" in
        nvidia_620)
            configure_nvidia_drm_branch "620" "${_lnv}"
            write_xorg_nvidia_conf
            ;;
        nvidia_580)
            configure_nvidia_drm_branch "580" "${_lnv}"
            write_xorg_nvidia_conf
            ;;
        nvidia_470)
            cleanup_nvidia_branches "470"
            install_nvidia_top_pkg "nvidia-driver-470" "470"
            install_checked_packages "nvidia-xconfig" "libva-utils"
            if [ "${_lnv}" = "yes" ]; then
                install_checked_packages "libc6-shim" "linux-nvidia-libs-470"
            fi
            del_loader_key "hw.nvidiadrm.fbdev"
            del_loader_key "hw.nvidiadrm.modeset"
            sysrc kld_list-="nvidia-drm" >/dev/null 2>&1 || true
            sysrc kld_list-="nvidia" >/dev/null 2>&1 || true
            if ensure_nvidia_kmods_sync "470"; then
                sysrc kld_list+="nvidia-modeset" >/dev/null
            else
                sysrc kld_list-="nvidia-modeset" >/dev/null 2>&1 || true
                DM_CHOICE="none"
            fi
            write_xorg_nvidia_conf
            ;;
        hybrid_intel_nvidia)
            _hb="580"
            if [ "${NVIDIA_BRANCH}" = "620" ]; then
                _hb="620"
            fi
            install_packages "drm-kmod"
            env ASSUME_ALWAYS_YES="yes" fwget -q || true
            install_checked_packages "libva-intel-media-driver"
            sysrc kld_list+="i915kms" >/dev/null
            configure_nvidia_drm_branch "${_hb}" "${_lnv}"
            rm -f "/usr/local/etc/X11/xorg.conf.d/10-nvidia.conf"
            rm -f "/usr/local/etc/X11/xorg.conf.d/20-nvidia.conf"
            rm -f "/usr/local/etc/X11/xorg.conf.d/10-amdgpu.conf"
            ;;
        amd)
            install_packages "drm-kmod" "xf86-video-amdgpu"
            install_checked_packages "libva-utils"
            env ASSUME_ALWAYS_YES="yes" fwget -q || true
            sysrc kld_list+="amdgpu" >/dev/null
            rm -f "/usr/local/etc/X11/xorg.conf.d/10-nvidia.conf"
            rm -f "/usr/local/etc/X11/xorg.conf.d/20-nvidia.conf"
            {
                printf 'Section "Device"\n'
                printf '    Identifier     "AMD Radeon GPU"\n'
                printf '    Driver         "amdgpu"\n'
                printf '    Option         "TearFree" "true"\n'
                printf 'EndSection\n'
            } | write_file_atomic "/usr/local/etc/X11/xorg.conf.d/10-amdgpu.conf" "0644" "root:wheel"
            ;;
        intel)
            install_packages "drm-kmod"
            install_checked_packages "libva-intel-media-driver" "libva-utils"
            env ASSUME_ALWAYS_YES="yes" fwget -q || true
            sysrc kld_list+="i915kms" >/dev/null
            rm -f "/usr/local/etc/X11/xorg.conf.d/10-nvidia.conf"
            rm -f "/usr/local/etc/X11/xorg.conf.d/20-nvidia.conf"
            rm -f "/usr/local/etc/X11/xorg.conf.d/10-amdgpu.conf"
            ;;
        radeon)
            install_packages "drm-kmod"
            env ASSUME_ALWAYS_YES="yes" fwget -q || true
            sysrc kld_list+="radeonkms" >/dev/null
            rm -f "/usr/local/etc/X11/xorg.conf.d/10-nvidia.conf"
            rm -f "/usr/local/etc/X11/xorg.conf.d/10-amdgpu.conf"
            ;;
        vbox)
            install_packages "virtualbox-ose-additions-72"
            sysrc vboxguest_enable="YES" >/dev/null
            sysrc vboxservice_enable="YES" >/dev/null
            ;;
        vmware)
            install_packages "xf86-video-vmware" "open-vm-tools"
            sysrc vmware_guestd_enable="YES" >/dev/null
            ;;
        scfb)
            install_packages "xf86-video-scfb"
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Module 8: Desktop Environments, Audio, CUPS/FUSE/devfs, Apps & SDDM
# ------------------------------------------------------------------------------
mod_apply_desktop_and_services() {
    install_packages "xorg" "setxkbmap" "seatd" "dbus"
    install_checked_packages "avahi-app" "avahi" "xdg-user-dirs"
    sysrc dbus_enable="YES" >/dev/null
    sysrc seatd_enable="YES" >/dev/null
    sysrc avahi_daemon_enable="YES" >/dev/null

    case "${DE_CHOICES}" in *"plasma6"*) install_packages "plasma6-plasma" "konsole" "dolphin" ;; esac
    case "${DE_CHOICES}" in *"xfce"*)    install_packages "xfce" ;; esac
    case "${DE_CHOICES}" in *"mate"*)    install_packages "mate" ;; esac
    case "${EXTRA_CHOICES}" in *"opt_xwayland"*) install_packages "xwayland" ;; esac

    case "${EXTRA_CHOICES}" in
        *"opt_audio"*)
            install_packages "pipewire" "wireplumber" "pavucontrol" "freedesktop-sound-theme"
            if [ "${AUDIO_UNIT_CHOICE}" != "keep" ] && [ -n "${AUDIO_UNIT_CHOICE}" ]; then
                set_sysctl_kv "hw.snd.default_unit" "${AUDIO_UNIT_CHOICE}"
            fi
            ;;
    esac

    _ndev="no"
    _vbox_h="no"

    case "${EXTRA_CHOICES}" in
        *"opt_cups"*)
            _ndev="yes"
            install_packages "cups" "cups-filters" "system-config-printer" "fusefs-ntfs"
            install_checked_packages "gutenprint" "hplip" "fusefs-ext2" "fusefs-exfat" "fusefs-hfsfuse"
            sysrc kld_list+="fusefs" >/dev/null
            sysrc kld_list+="ext2fs" >/dev/null
            kldstat -q -m fusefs || kldload fusefs >/dev/null 2>&1 || true
            kldstat -q -m ext2fs || kldload ext2fs >/dev/null 2>&1 || true
            sysrc cupsd_enable="YES" >/dev/null
            ;;
    esac

    case "${EXTRA_CHOICES}" in
        *"opt_vbox"*)
            if [ "${VM_GUEST}" = "none" ]; then
                _ndev="yes"; _vbox_h="yes"
                install_packages "virtualbox-ose-72"
                set_loader_kv "vboxdrv_load" "YES"
                sysrc vboxnet_enable="YES" >/dev/null
                kldstat -q -m vboxdrv || kldload vboxdrv >/dev/null 2>&1 || true
            fi
            ;;
    esac

    if [ "${_ndev}" = "yes" ]; then
        if [ ! -f "/etc/devfs.rules" ]; then
            : > "/etc/devfs.rules"
        fi
        TMP_WORK_FILE="/etc/devfs.rules.tmp.$$"
        awk '
            BEGIN               { sk = 0 }
            /^\[localrules=5\]/ { sk = 1; next }
            /^\[/               { sk = 0 }
            sk == 0             { print $0 }
        ' "/etc/devfs.rules" > "${TMP_WORK_FILE}"
        {
            printf '[localrules=5]\n'
            printf "add path 'da*' mode 0660 group operator\n"
            printf "add path 'cd*' mode 0660 group operator\n"
            printf "add path 'uscanner*' mode 0660 group operator\n"
            printf "add path 'xpt*' mode 0660 group operator\n"
            printf "add path 'pass*' mode 0660 group operator\n"
            printf "add path 'md*' mode 0660 group operator\n"
            printf "add path 'msdosfs/*' mode 0660 group operator\n"
            printf "add path 'ext2fs/*' mode 0660 group operator\n"
            printf "add path 'ntfs/*' mode 0660 group operator\n"
            printf "add path 'usb/*' mode 0660 group operator\n"
            printf "add path 'video*' mode 0660 group video\n"
            printf "add path 'unlpt*' mode 0660 group cups\n"
            printf "add path 'lpt*' mode 0660 group cups\n"
            printf "add path 'ulpt*' mode 0660 group cups\n"
            if [ "${_vbox_h}" = "yes" ]; then
                printf "add path 'vboxnetctl' mode 0660 group vboxusers\n"
            fi
        } >> "${TMP_WORK_FILE}"
        if ! cmp -s "${TMP_WORK_FILE}" "/etc/devfs.rules"; then
            chmod 0644 "${TMP_WORK_FILE}"
            chown root:wheel "${TMP_WORK_FILE}"
            mv "${TMP_WORK_FILE}" "/etc/devfs.rules"
        else
            rm -f "${TMP_WORK_FILE}"
        fi
        TMP_WORK_FILE=""
        sysrc devfs_system_ruleset="localrules" >/dev/null
        service devfs restart >/dev/null 2>&1 || true
    fi

    case "${EXTRA_CHOICES}" in *"opt_cups"*) service cupsd restart >/dev/null 2>&1 || true ;; esac
    if [ "${_vbox_h}" = "yes" ]; then
        service vboxnet restart >/dev/null 2>&1 || true
    fi

    case "${EXTRA_CHOICES}" in
        *"opt_media"*)
            install_checked_packages "firefox" "octopkg" "vlc" "mpv" "ffmpeg" \
                "gstreamer1-libav" "gstreamer1-plugins-good" "gstreamer1-plugins-bad" \
                "gstreamer1-plugins-ugly" "libbluray" "libdvdread" "libdvdnav" "signal-cli"
            ;;
    esac

    if [ "${DM_CHOICE}" = "sddm" ]; then
        install_packages "sddm"
        sysrc sddm_enable="YES" >/dev/null
        _sddm_loc="${LOCALE_CHOICE}"
        if [ -f "/usr/local/etc/rc.d/sddm" ] \
           && grep -q 'sddm_lang.*\.UTF-8' "/usr/local/etc/rc.d/sddm"; then
            _sddm_loc="${LOCALE_CHOICE%.UTF-8}"
        fi
        sysrc sddm_lang="${_sddm_loc}" >/dev/null
    else
        sysrc sddm_enable="NO" >/dev/null
    fi
}

# ------------------------------------------------------------------------------
# Module 9: Apply hardware and desktop groups to confirmed user (idempotent)
# ------------------------------------------------------------------------------
mod_apply_user_groups() {
    for _g in wheel operator video seatd cups vboxusers; do
        if ! pw groupshow "${_g}" >/dev/null 2>&1; then
            pw groupadd "${_g}"
        fi
        pw groupmod "${_g}" -m "${TARGET_USER}"
    done
}

# ------------------------------------------------------------------------------
# Module 10: Apply keyboard to vt(4), X11, SDDM (Breeze + Xsetup) & Wayland
#            + KWin Wayland NVIDIA software cursor fix (KWIN_FORCE_SW_CURSOR=1)
# ------------------------------------------------------------------------------
write_kxkbrc_content() {
    printf '[Layout]\n'
    printf 'LayoutList=%s\n' "${XKB_LAYOUT}"
    printf 'Model=pc105\n'
    printf 'Options=terminate:ctrl_alt_bksp\n'
    printf 'ResetOldOptions=true\n'
    printf 'Use=true\n'
    if [ -n "${XKB_VARIANT}" ]; then
        printf 'VariantList=%s\n' "${XKB_VARIANT}"
    fi
}

mod_apply_keyboard_and_wayland() {
    sysrc keymap="${VT_KEYMAP}" >/dev/null
    kbdcontrol -l "${VT_KEYMAP}" >/dev/null 2>&1 || true

    rm -f "/usr/local/etc/X11/xorg.conf.d/20-keyboards.conf"
    {
        printf 'Section "ServerFlags"\n'
        printf '    Option "DontZap" "false"\n'
        printf 'EndSection\n\n'
        printf 'Section "InputClass"\n'
        printf '    Identifier      "System Keyboard"\n'
        printf '    MatchIsKeyboard "on"\n'
        printf '    Option          "XkbLayout" "%s"\n' "${XKB_LAYOUT}"
        if [ -n "${XKB_VARIANT}" ]; then
            printf '    Option          "XkbVariant" "%s"\n' "${XKB_VARIANT}"
        fi
        printf '    Option          "XkbOptions" "terminate:ctrl_alt_bksp"\n'
        printf 'EndSection\n'
    } | write_file_atomic "/usr/local/etc/X11/xorg.conf.d/20-keyboard.conf" "0644" "root:wheel"

    # SDDM Breeze theme + authoritative Xsetup keyboard layout (no 'us,' prefix)
    if [ -d "/usr/local/share/sddm" ]; then
        if [ -d "/usr/local/share/sddm/themes/breeze" ]; then
            {
                printf '[Theme]\n'
                printf 'Current=breeze\n'
            } | write_file_atomic "/usr/local/etc/sddm.conf.d/10-theme.conf" "0644" "root:wheel"
        fi
        {
            printf '#!/bin/sh\n'
            printf '# Managed by FreeBSD Workstation Post-Installer\n'
            printf 'if [ -x /usr/local/bin/setxkbmap ]; then\n'
            if [ -n "${XKB_VARIANT}" ]; then
                printf '    /usr/local/bin/setxkbmap -model pc105 -layout "%s" -variant "%s"\n' \
                    "${XKB_LAYOUT}" "${XKB_VARIANT}"
            else
                printf '    /usr/local/bin/setxkbmap -model pc105 -layout "%s"\n' \
                    "${XKB_LAYOUT}"
            fi
            printf 'fi\n'
        } | write_file_atomic "/usr/local/share/sddm/scripts/Xsetup" "0755" "root:wheel"
    fi

    # System-wide & per-user KDE Plasma 6 Wayland XKB and locale configuration
    write_kxkbrc_content \
        | write_file_atomic "/usr/local/etc/xdg/kxkbrc" "0644" "root:wheel"

    _is_nv_gpu="no"
    case "${GPU_CHOICE}" in
        nvidia_620|nvidia_580|nvidia_470|hybrid_intel_nvidia)
            _is_nv_gpu="yes"
            ;;
    esac

    if [ "${_is_nv_gpu}" = "yes" ]; then
        {
            printf '#!/bin/sh\n'
            printf 'export KWIN_FORCE_SW_CURSOR=1\n'
        } | write_file_atomic "/usr/local/etc/xdg/plasma-workspace/env/kwin-nvidia.sh" "0755" "root:wheel"
    else
        rm -f "/usr/local/etc/xdg/plasma-workspace/env/kwin-nvidia.sh"
    fi

    if [ -n "${TARGET_HOME}" ] && [ -d "${TARGET_HOME}" ]; then
        _uown="${TARGET_UID}:${TARGET_GID}"
        ensure_user_dir "${TARGET_HOME}/.config"

        write_kxkbrc_content \
            | write_file_atomic "${TARGET_HOME}/.config/kxkbrc" "0600" "${_uown}"

        {
            printf '[Formats]\n'
            printf 'LANG=%s\n' "${LOCALE_CHOICE}"
        } | write_file_atomic "${TARGET_HOME}/.config/plasma-localerc" "0600" "${_uown}"

        if [ "${_is_nv_gpu}" = "yes" ]; then
            ensure_user_dir "${TARGET_HOME}/.config/plasma-workspace"
            ensure_user_dir "${TARGET_HOME}/.config/plasma-workspace/env"
            {
                printf '#!/bin/sh\n'
                printf 'export KWIN_FORCE_SW_CURSOR=1\n'
            } | write_file_atomic "${TARGET_HOME}/.config/plasma-workspace/env/kwin-nvidia.sh" "0755" "${_uown}"
        else
            rm -f "${TARGET_HOME}/.config/plasma-workspace/env/kwin-nvidia.sh"
        fi
    fi
}

# ------------------------------------------------------------------------------
# Module 11: Configure locale in /etc/login.conf and rebuild DB via cap_mkdb
# ------------------------------------------------------------------------------
mod_apply_locale() {
    if ! locale -a | grep -Fxq "${LOCALE_CHOICE}"; then
        printf 'Error: Locale "%s" missing in /usr/share/locale.\n' "${LOCALE_CHOICE}" >&2
        exit 1
    fi
    if [ ! -f "/etc/login.conf" ]; then
        printf 'Error: /etc/login.conf not found.\n' >&2
        exit 1
    fi

    TMP_WORK_FILE="/etc/login.conf.tmp.$$"
    awk -v loc="${LOCALE_CHOICE}" '
        BEGIN { ind = 0; cd = 0; ld = 0 }
        /^default([|:])|^default\\$/ { ind = 1 }
        ind == 1 {
            if ($0 ~ /^[[:space:]]*:charset=[^:]*:\\?[[:space:]]*$/) {
                bs = ($0 ~ /\\[[:space:]]*$/); cd = 1
                if (bs) { print "\t:charset=UTF-8:\\" }
                else if (!ld) {
                    print "\t:charset=UTF-8:\\"; print "\t:lang=" loc ":"
                    ld = 1; ind = 0
                } else { print "\t:charset=UTF-8:"; ind = 0 }
                next
            }
            if ($0 ~ /^[[:space:]]*:lang=[^:]*:\\?[[:space:]]*$/) {
                bs = ($0 ~ /\\[[:space:]]*$/); ld = 1
                if (bs) { print "\t:lang=" loc ":\\" }
                else if (!cd) {
                    print "\t:charset=UTF-8:\\"; print "\t:lang=" loc ":"
                    cd = 1; ind = 0
                } else { print "\t:lang=" loc ":"; ind = 0 }
                next
            }
            if ($0 ~ /[^[:space:]]/ && $0 !~ /^[[:space:]]*#/ && $0 !~ /\\[[:space:]]*$/) {
                if (!cd && !ld) {
                    print $0 "\\"; print "\t:charset=UTF-8:\\"; print "\t:lang=" loc ":"
                } else if (!cd) { print $0 "\\"; print "\t:charset=UTF-8:" }
                else if (!ld) { print $0 "\\"; print "\t:lang=" loc ":" }
                else { print $0 }
                ind = 0; next
            }
        }
        { print $0 }
    ' "/etc/login.conf" > "${TMP_WORK_FILE}"

    if ! cmp -s "${TMP_WORK_FILE}" "/etc/login.conf"; then
        chmod 0644 "${TMP_WORK_FILE}"
        chown root:wheel "${TMP_WORK_FILE}"
        mv "${TMP_WORK_FILE}" "/etc/login.conf"
    else
        rm -f "${TMP_WORK_FILE}"
    fi
    TMP_WORK_FILE=""
    cap_mkdb /etc/login.conf
}

# ------------------------------------------------------------------------------
# Main execution pipeline
# ------------------------------------------------------------------------------
main() {
    exec 3>&1
    mod_preflight
    mod_detect_and_confirm_user
    mod_detect_and_confirm_l10n
    mod_detect_gpu
    mod_collect_desktop_choices

    clear
    printf 'Applying FreeBSD workstation configuration and installing packages...\n'

    mod_apply_system_base
    mod_apply_gpu
    mod_apply_desktop_and_services
    mod_apply_user_groups
    mod_apply_keyboard_and_wayland
    mod_apply_locale

    _gs="${GPU_CHOICE}"
    if [ -n "${NVIDIA_PCI_ID}" ]; then
        _gs="${GPU_CHOICE} (${NVIDIA_MODEL} / ${NVIDIA_PCI_ID})"
    fi

    _sum="Workstation setup completed.\n\n"
    _sum="${_sum}- User           : ${TARGET_USER} (UID ${TARGET_UID})\n"
    _sum="${_sum}- Keyboard       : ${VT_KEYMAP} (X11/SDDM/Wayland: ${XKB_LAYOUT} ${XKB_VARIANT})\n"
    _sum="${_sum}- System Locale  : ${LOCALE_CHOICE} (login.conf + SDDM + Plasma)\n"
    _sum="${_sum}- Desktop(s)     : ${DE_CHOICES}\n"
    _sum="${_sum}- GPU Profile    : ${_gs}\n"
    _sum="${_sum}- NVIDIA / ABI   : ${KMOD_ABI_STATUS}\n"
    _sum="${_sum}- Display Mgr    : ${DM_CHOICE}\n\n"
    _sum="${_sum}Reboot the system if kernel modules or services were updated."

    bsddialog --backtitle "${BACKTITLE}" --title "Configuration Complete" \
        --msgbox "${_sum}" 0 0
    clear
}

main "$@"
# EOF install-workstation-v1.8.sh