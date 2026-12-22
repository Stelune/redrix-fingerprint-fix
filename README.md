# HP Elite Dragonfly Chromebook (Google Redrix) 指纹一键修复包

针对 **HP Elite Dragonfly Chromebook (`Google Redrix`)** 在 Arch Linux 下无法使用内置 CrOS FPMCU 指纹识别器的问题，提供开箱即用的一键修复脚本、预编译软件包以及可复现的源码编译配方。

---

## 一、已验证的电脑与系统环境

| 项目 | 实测配置 |
| --- | --- |
| **机型** | HP Elite Dragonfly Chromebook |
| **DMI 信息** | Vendor: `Google` / Product: `Redrix` / Version: `rev3` |
| **CPU / 内存** | 12th Gen Intel Core i7-1265U / 32 GiB |
| **固件 (BIOS)** | `coreboot` / `Google_Redrix.14505.914.0` (`11/25/2025`) |
| **操作系统** | Arch Linux (x86_64, rolling) |
| **内核版本** | `linux 7.3.9.arch1-1` |
| **桌面环境** | GNOME `51.2` (`gnome-shell 1:51.2-1`, `gdm 51.2-1`) |
| **指纹硬件** | CrOS FPMCU over SPI (`spi-PRP0001:01` → `/dev/cros_fp`) |
| **指纹传感器** | `FPC1025`（`vendor: FPC`, `product: 9`, `model: 21b`, `EC_CMD_FP_INFO` 仅支持 v2/v3，模板 v4，单模板 5156B，最多 5 枚） |
| **关键软件版本** | `fprintd 1.94.5-2`、`libfprint-crfpmoc 1.94.100.mr512.fpv3-4` |

> 其他搭载同类 CrOS FPMCU（`/dev/cros_fp`）且 `EC_CMD_FP_INFO` 为 v2/v3 的 Brya / Alder Lake Chromebook 理论上同样适用（可使用 `--force` 跳过机型名检查）。

---

## 二、问题根因与本修复包做了什么

1. **上游官方 `libfprint` 尚未合并 CrOS FPMCU (`crfpmoc`) 驱动**，且上游草稿 [Freedesktop GitLab MR !512](https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/512)（commit `56442591a5c302a906289f30988fb50fc3d82ed6`）在 Redrix 上存在 4 个致命缺陷，本包中的补丁 `src/crfpmoc-redrix-fixes.patch` 已全部修复：
   - **协议版本协商**：原 MR 硬编码 `EC_CMD_FP_INFO` v1，而 Redrix FPMCU 固件仅支持 v2/v3。修复为通过 `EC_CMD_GET_CMD_VERSIONS (0x0008)` 自动协商 v1/v2/v3 并兼容解析响应头。
   - **修复 `EC_CMD_FP_MODE` 响应长度**：原 MR 中 4 处 `EC_CMD_FP_MODE` 调用将 `insize` 写成了 `0`（实际返回 4 字节模式字），导致 `EMSGSIZE` 报错。已修正为 `sizeof(struct crfpmoc_ec_response_fp_mode)`。
   - **修复事件回调签名导致的段错误**：`crfpmoc_read_bytes()` 作为 `GPollableSourceFunc` 缺少首个 `GObject *pollable_stream` 参数，并在事件循环中漏掉 `g_source_unref()`，导致按压手指时 `fprintd` 崩溃。已修正签名与引用计数。
   - **持久化加密种子与上下文**：原 MR 每次 `crfpmoc_open()` 都随机生成新的 `seed` 与 `context`，导致 `fprintd` 空闲退出或重启后所有已录入指纹失效（`EC_RES_UNAVAILABLE`）。已修复为将 64 字节密钥持久化保存到 `/var/lib/fprint/.crfpmoc_keys`（权限 `0600`）。
2. **放行 systemd 设备沙箱**：`fprintd.service` 默认启用严格设备隔离，安装 `/etc/systemd/system/fprintd.service.d/cros_fp.conf` 显式授权 `DeviceAllow=/dev/cros_fp rw`。
3. **打通全场景指纹认证**：
   - **GNOME 锁屏**：GDM 默认通过 `gdm-fingerprint` 接入 `pam_fprintd.so`，录入指纹后自动生效。（注：GNOME 51 上游已刻意禁用首次开机登录界面的指纹登录，仅保留锁屏/重认证场景。）
   - **修复 GNOME 51 锁屏注销与 `faillock` 锁定 Bug**：Arch Linux 默认未安装 SSSD 的 `gdm-switchable-auth` PAM 模块，但 GNOME 51 默认启用了 `org.gnome.login-screen enable-switchable-authentication = true`，与 `gdm-fingerprint` 同时启用时会在锁屏/休眠唤醒后触发认证器死循环，瞬间拉起 200+ 个 `gdm-password` 进程撑爆 FD 导致会话强制注销并触发 `pam_faillock` 锁定。本脚本会自动检测并在缺少 `gdm-switchable-auth` 时关闭该项设置。
   - **终端 `sudo`**：自动备份并修改 `/etc/pam.d/sudo`，在首个 `auth` 规则前插入 `auth sufficient pam_fprintd.so`。
   - **Polkit 图形授权弹窗**：自动备份并修改 `/etc/pam.d/polkit-1`，在首个 `auth` 规则前插入 `auth sufficient pam_fprintd.so`。

---

## 三、目录结构

```text
redrix-fingerprint-fix/
├── install.sh                                           # 一键安装脚本
├── uninstall.sh                                         # 一键回滚卸载脚本
├── README.md                                            # 本说明文档
├── pkg/
│   └── libfprint-crfpmoc-1.94.100.mr512.fpv3-4-x86_64.pkg.tar.zst  # 预编译 Arch 软件包
└── src/
    ├── PKGBUILD                                         # 可复现源码构建脚本（拉取 Freedesktop 官方源码）
    └── crfpmoc-redrix-fixes.patch                       # 针对 MR !512 的 4 项核心修复补丁
```

---

## 四、一键使用方法

### 方式一：直接克隆仓库运行（推荐）

```bash
git clone https://github.com/Stelune/redrix-fingerprint-fix.git
cd redrix-fingerprint-fix
sudo ./install.sh
```

### 方式二：下载 Release 压缩包

前往 [Releases](https://github.com/Stelune/redrix-fingerprint-fix/releases) 下载 `redrix-fingerprint-fix.tar.gz`，解压后执行：

```bash
tar -xzf redrix-fingerprint-fix.tar.gz
cd redrix-fingerprint-fix
sudo ./install.sh
```

> 同系列配套项目：如果你的同型号设备摄像头也无法使用，请参阅 [Stelune/redrix-camera-fix](https://github.com/Stelune/redrix-camera-fix)。

常用可选参数：

- `sudo ./install.sh --build`：不安装预编译包，而是从 `src/PKGBUILD` + `src/crfpmoc-redrix-fixes.patch` 在本机重新编译（当未来 Arch 系统升级了 `openssl` / `glib2` 导致共享库 ABI 变化时推荐使用）。
- `sudo ./install.sh --no-sudo-pam`：不启用终端 `sudo` 指纹认证。
- `sudo ./install.sh --no-polkit-pam`：不启用 Polkit 图形授权指纹认证。
- `sudo ./install.sh --force`：跳过 `Redrix` 机型名校验。

安装完成后，以**普通用户**身份录入并验证指纹：

```bash
fprintd-enroll
fprintd-verify
sudo -k && sudo true
```

> **提示**：如果机器之前运行过其他指纹工具（如 `rust-fp`）导致 FPMCU 已经设置了临时种子，首次 `fprintd-enroll` 若报 `enroll-unknown-error`，请**重启一次电脑**（冷重置 FPMCU 种子状态）后再执行 `fprintd-enroll`。

---

## 五、卸载与回滚

```bash
sudo ./uninstall.sh
```

如需同时将 `libfprint-crfpmoc` 切回 Arch 官方仓库原版 `libfprint`：

```bash
sudo ./uninstall.sh --restore-stock-libfprint
```

---

## 六、注意事项

- `/var/lib/fprint/.crfpmoc_keys` 保存了与 FPMCU 绑定的 `seed` 和 `context`，**切勿随意删除**，否则已录入的指纹将无法解密，需要重启后重新 `fprintd-enroll`。
- 本软件包的 `provides` 声明为 `libfprint=1.94.100` 与 `libfprint-2.so=2-64`，日常 `pacman -Syu` 不会覆盖它；若日后 Arch 官方 `fprintd` 要求更新的 `libfprint` 版本或共享库 soname 变更，只需重新运行 `sudo ./install.sh --build` 即可。
