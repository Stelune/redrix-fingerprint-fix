#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="/var/backups/redrix-fingerprint-fix"
DROPIN_DIR="/etc/systemd/system/fprintd.service.d"
DROPIN_FILE="${DROPIN_DIR}/cros_fp.conf"

BUILD_FROM_SRC=0
CONFIGURE_SUDO_PAM=1
CONFIGURE_POLKIT_PAM=1
FORCE=0

usage() {
  cat <<'EOF'
用法: sudo ./install.sh [选项]

HP Elite Dragonfly Chromebook (Google Redrix) Arch Linux 指纹一键修复脚本

选项:
  --build           从 src/PKGBUILD + 补丁重新编译 libfprint-crfpmoc（默认安装预编译包）
  --no-sudo-pam     不修改 /etc/pam.d/sudo
  --no-polkit-pam   不修改 /etc/pam.d/polkit-1
  --force           跳过机型 (Google Redrix) / 设备校验
  -h, --help        显示帮助
EOF
}

log()  { printf '\033[1;32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR ]\033[0m %s\n' "$*" >&2; }

while (($# > 0)); do
  case "$1" in
    --build)          BUILD_FROM_SRC=1 ;;
    --no-sudo-pam)    CONFIGURE_SUDO_PAM=0 ;;
    --no-polkit-pam)  CONFIGURE_POLKIT_PAM=0 ;;
    --force)          FORCE=1 ;;
    -h|--help)        usage; exit 0 ;;
    *)                err "未知参数: $1"; usage; exit 1 ;;
  esac
  shift
done

if [[ $EUID -ne 0 ]]; then
  err "请使用 root 权限运行，例如: sudo ./install.sh"
  exit 1
fi

if ! command -v pacman >/dev/null 2>&1; then
  err "未检测到 pacman，本脚本仅适用于 Arch Linux 及其衍生发行版。"
  exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(logname 2>/dev/null || true)"
fi

# 1. 硬件与机型检查
SYS_VENDOR="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || echo unknown)"
PRODUCT_NAME="$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo unknown)"
BIOS_VERSION="$(cat /sys/class/dmi/id/bios_version 2>/dev/null || echo unknown)"
log "检测到主机: Vendor=${SYS_VENDOR}, Product=${PRODUCT_NAME}, Firmware=${BIOS_VERSION}"

if [[ "$PRODUCT_NAME" != "Redrix" ]]; then
  if ((FORCE == 0)); then
    warn "当前机型为 '${PRODUCT_NAME}'，并非测试机型 'Redrix'。"
    warn "如果该机型同样使用 CrOS FPMCU (/dev/cros_fp)，可加 --force 继续。"
    exit 1
  else
    warn "已通过 --force 跳过机型检查。"
  fi
fi

if [[ ! -e /dev/cros_fp ]]; then
  if ((FORCE == 0)); then
    err "未检测到 /dev/cros_fp 设备节点，请确认内核已加载 cros_ec_spi / cros_ec_chardev 驱动。"
    exit 1
  else
    warn "未检测到 /dev/cros_fp，已通过 --force 继续。"
  fi
else
  log "已检测到 CrOS FPMCU 设备节点: /dev/cros_fp"
fi

# 2. 获取或编译 libfprint-crfpmoc 软件包
PKG_FILE=""
if ((BUILD_FROM_SRC == 1)); then
  if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
    err "--build 模式需要通过普通用户的 sudo 运行（makepkg 禁止以 root 运行）。"
    exit 1
  fi
  log "正在以用户 '${TARGET_USER}' 从源码重新编译 libfprint-crfpmoc..."
  BUILD_TMP="$(mktemp -d /tmp/redrix-fp-build.XXXXXX)"
  trap 'rm -rf "$BUILD_TMP"' EXIT
  cp -a "${SCRIPT_DIR}/src/PKGBUILD" "${SCRIPT_DIR}/src/crfpmoc-redrix-fixes.patch" "$BUILD_TMP/"
  chown -R "${TARGET_USER}:${TARGET_USER}" "$BUILD_TMP"
  su - "$TARGET_USER" -c "cd '$BUILD_TMP' && makepkg -s --nocheck --noconfirm"
  PKG_FILE="$(find "$BUILD_TMP" -maxdepth 1 -type f -name 'libfprint-crfpmoc-*.pkg.tar.*' ! -name '*-debug-*' | sort | tail -n1)"
  if [[ -z "$PKG_FILE" ]]; then
    err "编译完成但未找到生成的软件包。"
    exit 1
  fi
else
  PKG_FILE="$(find "${SCRIPT_DIR}/pkg" -maxdepth 1 -type f -name 'libfprint-crfpmoc-*.pkg.tar.*' ! -name '*-debug-*' | sort | tail -n1)"
  if [[ -z "$PKG_FILE" ]]; then
    err "未在 ${SCRIPT_DIR}/pkg/ 找到预编译包，请使用 --build 从源码编译。"
    exit 1
  fi
fi

# 3. 安装 libfprint-crfpmoc 与 fprintd
log "正在安装 $(basename "$PKG_FILE")（如已安装原版 libfprint 将自动替换）..."
pacman -U --noconfirm --ask=4 "$PKG_FILE"

log "正在确保 fprintd 已安装..."
pacman -S --needed --noconfirm fprintd

# 4. 配置 fprintd systemd drop-in，放行 /dev/cros_fp 设备访问
log "正在写入 systemd drop-in: ${DROPIN_FILE}"
install -d -m 0755 "$DROPIN_DIR"
cat > "$DROPIN_FILE" <<'EOF'
[Service]
DeviceAllow=/dev/cros_fp rw
EOF
chmod 0644 "$DROPIN_FILE"

# 5. 配置 PAM（sudo / polkit-1）
configure_pam_service() {
  local svc="$1"
  local etc_file="/etc/pam.d/${svc}"
  local usr_file="/usr/lib/pam.d/${svc}"

  install -d -m 0700 "$BACKUP_DIR"

  if [[ ! -f "$etc_file" ]]; then
    if [[ -f "$usr_file" ]]; then
      cp -a "$usr_file" "$etc_file"
      touch "${BACKUP_DIR}/${svc}.created_from_usr"
      log "已从 ${usr_file} 复制创建 ${etc_file}"
    else
      warn "未找到 ${etc_file} 或 ${usr_file}，跳过 ${svc} PAM 配置。"
      return 0
    fi
  elif [[ ! -f "${BACKUP_DIR}/${svc}.bak" && ! -f "${BACKUP_DIR}/${svc}.created_from_usr" ]]; then
    cp -a "$etc_file" "${BACKUP_DIR}/${svc}.bak"
    log "已备份 ${etc_file} -> ${BACKUP_DIR}/${svc}.bak"
  fi

  if grep -Eq '^[[:space:]]*auth[[:space:]].*pam_fprintd\.so' "$etc_file"; then
    log "${etc_file} 已包含 pam_fprintd.so，跳过重复添加。"
    return 0
  fi

  local tmp_file
  tmp_file="$(mktemp)"
  awk '
    BEGIN { inserted = 0 }
    !inserted && /^[[:space:]]*auth[[:space:]]/ {
      print "auth      sufficient pam_fprintd.so"
      inserted = 1
    }
    { print }
    END {
      if (!inserted) {
        print "auth      sufficient pam_fprintd.so"
      }
    }
  ' "$etc_file" > "$tmp_file"
  cat "$tmp_file" > "$etc_file"
  rm -f "$tmp_file"
  chmod 0644 "$etc_file"
  log "已在 ${etc_file} 顶部添加 auth sufficient pam_fprintd.so"
}

if ((CONFIGURE_SUDO_PAM == 1)); then
  configure_pam_service "sudo"
else
  log "已跳过 /etc/pam.d/sudo 配置 (--no-sudo-pam)。"
fi

if ((CONFIGURE_POLKIT_PAM == 1)); then
  configure_pam_service "polkit-1"
else
  log "已跳过 /etc/pam.d/polkit-1 配置 (--no-polkit-pam)。"
fi

# 6. 规避 GNOME 51+ (Arch) 锁屏 switchable-authentication 死循环 Bug
#    Arch 未安装 gdm-switchable-auth，但 GNOME 51 默认开启了
#    org.gnome.login-screen enable-switchable-authentication=true，
#    与 gdm-fingerprint 并存时会导致锁屏拉起数百个 gdm-password 进程、
#    撑爆 FD 引发强制注销并触发 pam_faillock 锁定。
if [[ ! -f /usr/lib/pam.d/gdm-switchable-auth && ! -f /etc/pam.d/gdm-switchable-auth ]] \
   && command -v gsettings >/dev/null 2>&1 \
   && gsettings list-keys org.gnome.login-screen 2>/dev/null | grep -qx 'enable-switchable-authentication'; then
  if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
    USER_UID="$(id -u "$TARGET_USER")"
    if [[ -S "/run/user/${USER_UID}/bus" ]]; then
      su - "$TARGET_USER" -c "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${USER_UID}/bus gsettings set org.gnome.login-screen enable-switchable-authentication false" \
        && log "已为用户 '${TARGET_USER}' 关闭 org.gnome.login-screen enable-switchable-authentication（修复 GNOME 51 锁屏注销 Bug）。" \
        || warn "未能自动设置 gsettings，请以普通用户手动执行: gsettings set org.gnome.login-screen enable-switchable-authentication false"
    elif command -v dbus-run-session >/dev/null 2>&1; then
      su - "$TARGET_USER" -c "dbus-run-session -- gsettings set org.gnome.login-screen enable-switchable-authentication false" \
        && log "已为用户 '${TARGET_USER}' 关闭 org.gnome.login-screen enable-switchable-authentication。" \
        || warn "未能自动设置 gsettings，请以普通用户手动执行: gsettings set org.gnome.login-screen enable-switchable-authentication false"
    fi
  fi
fi

# 7. 重载 systemd 并启动 fprintd 验证
log "正在重载 systemd 并重启 fprintd.service..."
systemctl daemon-reload
systemctl restart fprintd.service

if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
  log "正在检查 fprintd 设备识别状态 (用户: ${TARGET_USER})..."
  if fprintd-list "$TARGET_USER"; then
    log "fprintd 已成功识别 CrOS FPMCU 指纹设备！"
  else
    warn "fprintd-list 返回异常，请运行 'journalctl -u fprintd -n 30' 查看日志。"
  fi
fi

cat <<'EOF'

========================================================================
  Google Redrix 指纹修复安装完成！
========================================================================
后续步骤:
  1. 录入指纹（以当前普通用户执行，不需要 sudo）:
       fprintd-enroll
     （也可以在 GNOME「设置 -> 系统 -> 用户 -> 指纹登录」中图形化录入）
  2. 如果首次录入报错或之前装过其他指纹驱动（如 rust-fp）导致 FPMCU 处于
     旧种子状态，请先重启一次电脑后再执行 fprintd-enroll。
  3. 录入完成后可测试:
       fprintd-verify
       sudo -k && sudo true
  4. GNOME 锁屏/登录由 GDM 自带的 gdm-fingerprint 自动启用，无需额外配置。
EOF
