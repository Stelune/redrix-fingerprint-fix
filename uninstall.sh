#!/usr/bin/env bash
set -euo pipefail

BACKUP_DIR="/var/backups/redrix-fingerprint-fix"
DROPIN_FILE="/etc/systemd/system/fprintd.service.d/cros_fp.conf"

RESTORE_STOCK_LIBFPRINT=0

usage() {
  cat <<'EOF'
用法: sudo ./uninstall.sh [选项]

卸载 Google Redrix 指纹修复配置并恢复 PAM 备份。

选项:
  --restore-stock-libfprint   同时将 libfprint-crfpmoc 切回 Arch 官方原版 libfprint
  -h, --help                  显示帮助
EOF
}

log()  { printf '\033[1;32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR ]\033[0m %s\n' "$*" >&2; }

while (($# > 0)); do
  case "$1" in
    --restore-stock-libfprint) RESTORE_STOCK_LIBFPRINT=1 ;;
    -h|--help)                 usage; exit 0 ;;
    *)                         err "未知参数: $1"; usage; exit 1 ;;
  esac
  shift
done

if [[ $EUID -ne 0 ]]; then
  err "请使用 root 权限运行，例如: sudo ./uninstall.sh"
  exit 1
fi

restore_pam_service() {
  local svc="$1"
  local etc_file="/etc/pam.d/${svc}"

  if [[ -f "${BACKUP_DIR}/${svc}.created_from_usr" ]]; then
    rm -f "$etc_file" "${BACKUP_DIR}/${svc}.created_from_usr"
    log "已移除由本脚本创建的 ${etc_file}（恢复使用 /usr/lib/pam.d/${svc}）"
  elif [[ -f "${BACKUP_DIR}/${svc}.bak" ]]; then
    cp -a "${BACKUP_DIR}/${svc}.bak" "$etc_file"
    rm -f "${BACKUP_DIR}/${svc}.bak"
    log "已从备份恢复 ${etc_file}"
  elif [[ -f "$etc_file" ]] && grep -q 'pam_fprintd\.so' "$etc_file"; then
    local tmp_file
    tmp_file="$(mktemp)"
    grep -v 'pam_fprintd\.so' "$etc_file" > "$tmp_file"
    cat "$tmp_file" > "$etc_file"
    rm -f "$tmp_file"
    chmod 0644 "$etc_file"
    log "已从 ${etc_file} 移除 pam_fprintd.so 行"
  fi
}

restore_pam_service "sudo"
restore_pam_service "polkit-1"
rmdir "$BACKUP_DIR" 2>/dev/null || true

if [[ -f "$DROPIN_FILE" ]]; then
  rm -f "$DROPIN_FILE"
  rmdir /etc/systemd/system/fprintd.service.d 2>/dev/null || true
  log "已移除 ${DROPIN_FILE}"
fi

if ((RESTORE_STOCK_LIBFPRINT == 1)); then
  log "正在切回官方原版 libfprint..."
  pacman -S --noconfirm --ask=4 libfprint
else
  warn "保留了 libfprint-crfpmoc 与 /var/lib/fprint/.crfpmoc_keys。"
  warn "如需切回官方原版 libfprint，可运行: sudo pacman -S libfprint"
fi

systemctl daemon-reload
systemctl try-restart fprintd.service || true
log "卸载完成。"
