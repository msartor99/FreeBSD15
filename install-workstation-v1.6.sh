#!/bin/sh
# ==============================================================================
# File:        install-workstation-v1.6.sh
# Version:     1.6
# Description: Modular, idempotent FreeBSD 15.x / 16-CURRENT (amd64) workstation
#              post-installation script (UID 1000/1001, keymap/locale login.conf,
#              NVIDIA 620/580/470 & Optimus, AMD/Intel, Plasma6/XFCE/MATE, RL9).
# Author:      System Administration Team
# License:     BSD-2-Clause
# ==============================================================================

set -eu

SCRIPT_VERSION="1.6"
BACKTITLE="FreeBSD Workstation Post-Installer v${SCRIPT_VERSION}"
TMP_WORK_FILE=""

VM_GUEST="none"
CPU_VENDOR="unknown"
HAS_INTEL_IGPU="no"
NVIDIA_PCI_ID=""
NVIDIA_MODEL=""
NVIDIA_ARCH=""
NVIDIA_BRANCH=""

TARGET_USER=""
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

cleanup() {
    if [ -n "${TMP_WORK_FILE}" ] && [ -f "${TMP_WORK_FILE}" ]; then
        rm -f "${TMP_WORK_FILE}"
    fi
    exec 3>&- 2>/dev/null || true
}
trap cleanup EXIT INT TERM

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
# Helper: Idempotent key="value" updater for /boot/loader.conf (supports dots)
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

# ------------------------------------------------------------------------------
# Helper: Idempotent key remover for /boot/loader.conf (supports dots)
# ------------------------------------------------------------------------------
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
            env ASSUME_ALWAYS_YES="yes" pkg delete -fy "${_op}" >/dev/null 2>&1 || true
        fi
    done || true
}

write_xorg_nvidia_conf() {
    rm -f "/usr/local/etc/X11/xorg.conf.d/10-amdgpu.conf"
    rm -f "/usr/local/etc/X11/xorg.conf.d/20-nvidia.conf"
    mkdir -p "/usr/local/etc/X11/xorg.conf.d"
    {
        printf 'Section "Device"\n'
        printf '    Identifier     "NVIDIA Card"\n'
        printf '    Driver         "nvidia"\n'
        printf '    Option         "ModeValidation" "NoMaxResolutionCheck"\n'
        printf 'EndSection\n'
    } > "/usr/local/etc/X11/xorg.conf.d/10-nvidia.conf"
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

mod_preflight() {
    if [ "$(id -u)" -ne 0 ]; then
        printf 'Error: This script must be executed as root.\n' >&2
        exit 1
    fi
    if [ ! -t 0 ] || [ ! -t 1 ]; then
        printf 'Error: Interactive TTY required.\n' >&2
        exit 1
    fi

    VM_GUEST="$(sysctl -n kern.vm_guest 2>/dev/null || printf 'none')"
    _cpu="$(sysctl -n hw.model 2>/dev/null || true)"
    case "${_cpu}" in
        *AMD*|*amd*)     CPU_VENDOR="amd" ;;
        *Intel*|*intel*) CPU_VENDOR="intel" ;;
        *)               CPU_VENDOR="unknown" ;;
    esac

    _msg="This utility configures a FreeBSD 15.x / 16 workstation:\n"
    _msg="${_msg}- Primary user (UID 1000/1001) & hardware groups\n"
    _msg="${_msg}- Keyboard & locale (/etc/login.conf + cap_mkdb + SDDM)\n"
    _msg="${_msg}- GPU routing (NVIDIA 620/580/470, Hybrid Optimus, AMD, Intel)\n"
    _msg="${_msg}- Desktop choice (KDE Plasma 6, XFCE, MATE)\n"
    _msg="${_msg}- Sysctl tuning, Rocky Linux 9, PipeWire, CUPS/FUSE & apps\n\n"
    _msg="${_msg}All configuration steps are idempotent. Proceed?"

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
    env ASSUME_ALWAYS_YES="yes" pkg update -q
}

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
}

mod_detect_and_confirm_l10n() {
    _rckm="$(sysrc -n keymap 2>/dev/null || true)"
    _keep="no"

    if [ -n "${_rckm}" ] && [ "${_rckm}" != "NO" ]; then
        map_keymap_to_l10n "${_rckm}"
        _vd="${XKB_VARIANT:-none}"
        _kmsg="Detected installation console keymap:\n\n"
        _kmsg="${_kmsg}- Console keymap : ${VT_KEYMAP}\n"
        _kmsg="${_kmsg}- X11 layout     : ${XKB_LAYOUT} (variant: ${_vd})\n"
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
            "ch-fr.kbd" "Swiss French (X11: ch/fr -> fr_CH.UTF-8)" \
            "fr.kbd"    "French AZERTY (X11: fr   -> fr_FR.UTF-8)" \
            "ch.kbd"    "Swiss German (X11: ch    -> de_CH.UTF-8)" \
            "be.kbd"    "Belgian AZERTY (X11: be  -> fr_BE.UTF-8)" \
            "us.kbd"    "US English (X11: us      -> en_US.UTF-8)")"; then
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
        "nvidia_620"          "NVIDIA 620 DRM/X11 (Ampere / Ada / Blackwell)"       "${_f_620}" \
        "nvidia_580"          "NVIDIA 580 LTS DRM/X11 (RTX 4000 / Pascal / Maxwell)" "${_f_580}" \
        "nvidia_470"          "NVIDIA 470 Legacy X11 (Kepler GK1xx / GK2xx)"        "${_f_470}" \
        "hybrid_intel_nvidia" "Hybrid Intel + NVIDIA PRIME (Notebook / HP Z2 Mini)" "${_f_hyb}" \
        "amd"                 "AMD KMS + TearFree (RX 550 Polaris / Vega / RDNA)"   "${_f_amd}" \
        "intel"               "Intel KMS (drm-kmod + i915kms + VA-API)"             "${_f_int}" \
        "radeon"              "AMD Legacy KMS (drm-kmod + radeonkms)"               "off" \
        "vbox"                "VirtualBox Guest (virtualbox-ose-additions-72)"      "${_f_vbx}" \
        "vmware"              "VMware Guest (xf86-video-vmware + open-vm-tools)"    "${_f_vmw}" \
        "scfb"                "UEFI Framebuffer Fallback (xf86-video-scfb)"         "${_f_scf}")"; then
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
        "sddm" "SDDM Graphical Login Screen (localized)" \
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

configure_nvidia_drm_branch() {
    _nb="$1"
    _lnv="$2"
    cleanup_nvidia_branches "${_nb}"
    if [ "${_nb}" = "620" ]; then
        install_packages "nvidia-drm-kmod" "nvidia-settings"
        if [ "${_lnv}" = "yes" ]; then
            install_checked_packages "libc6-shim" "linux-nvidia-libs"
        fi
    else
        install_packages "nvidia-drm-kmod-580" "nvidia-settings"
        if [ "${_lnv}" = "yes" ]; then
            install_checked_packages "libc6-shim" "linux-nvidia-libs-580"
        fi
    fi
    install_checked_packages "nvidia-xconfig" "libva-utils"
    sysrc kld_list-="nvidia-modeset" >/dev/null 2>&1 || true
    sysrc kld_list-="nvidia" >/dev/null 2>&1 || true
    sysrc kld_list+="nvidia-drm" >/dev/null
    del_loader_key "hw.nvidiadrm.fbdev"
    set_loader_kv "hw.nvidiadrm.modeset" "1"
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
            install_packages "nvidia-driver-470" "nvidia-settings"
            install_checked_packages "nvidia-xconfig" "libva-utils"
            if [ "${_lnv}" = "yes" ]; then
                install_checked_packages "libc6-shim" "linux-nvidia-libs-470"
            fi
            sysrc kld_list-="nvidia-drm" >/dev/null 2>&1 || true
            sysrc kld_list-="nvidia" >/dev/null 2>&1 || true
            sysrc kld_list+="nvidia-modeset" >/dev/null
            del_loader_key "hw.nvidiadrm.fbdev"
            del_loader_key "hw.nvidiadrm.modeset"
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
            mkdir -p "/usr/local/etc/X11/xorg.conf.d"
            {
                printf 'Section "Device"\n'
                printf '    Identifier     "AMD Radeon GPU"\n'
                printf '    Driver         "amdgpu"\n'
                printf '    Option         "TearFree" "true"\n'
                printf 'EndSection\n'
            } > "/usr/local/etc/X11/xorg.conf.d/10-amdgpu.conf"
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

mod_apply_desktop_and_services() {
    install_packages "xorg" "seatd" "dbus"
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

mod_apply_user_groups() {
    for _g in wheel operator video seatd cups vboxusers; do
        if ! pw groupshow "${_g}" >/dev/null 2>&1; then
            pw groupadd "${_g}"
        fi
        pw groupmod "${_g}" -m "${TARGET_USER}"
    done
}

mod_apply_keyboard() {
    sysrc keymap="${VT_KEYMAP}" >/dev/null
    kbdcontrol -l "${VT_KEYMAP}" >/dev/null 2>&1 || true
    rm -f "/usr/local/etc/X11/xorg.conf.d/20-keyboards.conf"
    mkdir -p "/usr/local/etc/X11/xorg.conf.d"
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
    } > "/usr/local/etc/X11/xorg.conf.d/20-keyboard.conf"

    _xs="/usr/local/share/sddm/scripts/Xsetup"
    if [ "${DM_CHOICE}" = "sddm" ] && [ -f "${_xs}" ]; then
        TMP_WORK_FILE="${_xs}.tmp.$$"
        grep -Fv "# workstation-installer-xkb" "${_xs}" > "${TMP_WORK_FILE}" || true
        if [ -n "${XKB_VARIANT}" ]; then
            printf 'setxkbmap "%s" "%s" # workstation-installer-xkb\n' \
                "${XKB_LAYOUT}" "${XKB_VARIANT}" >> "${TMP_WORK_FILE}"
        else
            printf 'setxkbmap "%s" # workstation-installer-xkb\n' \
                "${XKB_LAYOUT}" >> "${TMP_WORK_FILE}"
        fi
        chmod 0755 "${TMP_WORK_FILE}"
        chown root:wheel "${TMP_WORK_FILE}"
        mv "${TMP_WORK_FILE}" "${_xs}"
        TMP_WORK_FILE=""
    fi
}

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
    mod_apply_keyboard
    mod_apply_locale

    _gs="${GPU_CHOICE}"
    if [ -n "${NVIDIA_PCI_ID}" ]; then
        _gs="${GPU_CHOICE} (${NVIDIA_MODEL} / ${NVIDIA_PCI_ID})"
    fi

    _sum="Workstation setup completed successfully.\n\n"
    _sum="${_sum}- User           : ${TARGET_USER}\n"
    _sum="${_sum}- Console Keymap : ${VT_KEYMAP} (X11: ${XKB_LAYOUT} ${XKB_VARIANT})\n"
    _sum="${_sum}- System Locale  : ${LOCALE_CHOICE} (login.conf + SDDM)\n"
    _sum="${_sum}- Desktop(s)     : ${DE_CHOICES}\n"
    _sum="${_sum}- GPU Profile    : ${_gs}\n"
    _sum="${_sum}- Display Mgr    : ${DM_CHOICE}\n\n"
    _sum="${_sum}Please reboot the system to load kernel modules and start services."

    bsddialog --backtitle "${BACKTITLE}" --title "Configuration Complete" \
        --msgbox "${_sum}" 0 0
    clear
}

main "$@"
# EOF install-workstation-v1.6.sh