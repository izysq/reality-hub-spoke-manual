# Tunnel Hub-Spoke 部署工具

中文运维手册 + 单文件跨平台部署脚本（Linux / macOS / Windows Git Bash / x86_64 / arm64）。

## 文件

| 文件 | 说明 |
|---|---|
| `tunnel.sh` | 单文件安装/维护脚本：部署服务端或客户端、多客户端注册令牌、维护参数、重启服务、开机自启 |
| `repair-rathole.sh` | 修复 Linux x86_64 服务端 rathole 缺少 `libssl.so.3` 启动失败（改用官方静态 musl v0.4.8，保留备份） |
| `OPERATIONS_MANUAL.md` | 中文运维手册（默认虚拟网段 `10.0.0.x`、隧道端口 `8443`） |
| `render.py` | 控制机侧清单校验与配置 bundle 渲染器 |
| `init_inventory.py` | 生成随机密钥的清单生成器（仅全新部署使用） |
| `fetch_binaries.sh` | 按锁定版本校验 SHA-256 并安装二进制（Linux） |

## 一键执行

Linux / macOS（保存到文件后执行，不要用管道喂脚本，否则交互菜单无法读取输入）：

```bash
curl -fsSL https://raw.githubusercontent.com/izysq/reality-hub-spoke-manual/main/tunnel.sh -o /tmp/tunnel.sh && sudo bash /tmp/tunnel.sh
```

Windows（以管理员身份打开 Git Bash / MSYS2）：

```bash
curl.exe -fsSL https://raw.githubusercontent.com/izysq/reality-hub-spoke-manual/main/tunnel.sh -o tunnel.sh && bash tunnel.sh
```

## 脚本功能

- 未安装：菜单选择部署服务端（hub）或客户端（node）；默认 IP 段 `10.0.0.x`、端口 `8443`，可自定义。
- 服务端自动生成首客户端并输出注册令牌；客户端可粘贴令牌并设置连接的服务端地址/端口。
- **客户端多服务器多活**：可在维护模式继续“添加一个服务器”，每添加一个服务器使用独立本机配置名、独立本地端口（SOCKS `1080+序号`、rathole-in `17000+序号`），已有服务器连接不需要重启；可单独修改某个服务器的地址/端口、重新导入令牌、删除某个服务器，或重启全部连接。
- 已安装：自动检测服务端/客户端并进入维护模式，可修改常用参数、增删客户端、重启服务；旧版单服务器客户端状态会自动升级为多服务器格式。
- **自动更新**：每次运行（不含 `--help` 和开机内部地址任务）检查 GitHub 上 `main/tunnel.sh` 版本；下载超时 30 秒则继续运行当前版本；发现更高版本且语法校验通过后原子替换自身并重新运行。
- **`ivpn` 命令**：部署或进入维护模式时自动安装；Linux/macOS 为 `/usr/local/bin/ivpn`（指向 `/usr/local/sbin/tunnel`），Windows 为 `%ProgramData%\tunnel\bin\ivpn.cmd`/`ivpn` 并加入系统 PATH。之后直接输入 `ivpn` 即可启动脚本（Windows 需重开终端）。
- **一键卸载**：服务端/客户端维护菜单均有卸载项，需输入 `UNINSTALL` 确认；卸载会停止并删除脚本安装的服务、配置、二进制、`ivpn` 命令和状态文件，不修改防火墙或其他业务。
- **Ctrl+C 退出**：在脚本菜单/提示处按 `Ctrl+C` 可立即退出并清理临时目录。
- 自动启动：Linux systemd、macOS launchd、Windows Task Scheduler。
- 不修改现有防火墙、云安全组、路由、sysctl、内核模块、全局 limits 或现有业务；遇到冲突停止并提示。

## 修复服务端 rathole 缺少 libssl.so.3

如果 hub 上 `systemctl status rathole-server` 出现：

```text
/usr/local/bin/rathole: error while loading shared libraries: libssl.so.3: cannot open shared object file
```

执行修复脚本（Linux x86_64，替换为官方静态 musl rathole v0.4.8，带 SHA-256 校验并备份旧二进制）：

```bash
curl -fsSL https://raw.githubusercontent.com/izysq/reality-hub-spoke-manual/main/repair-rathole.sh -o /tmp/repair-rathole.sh && sudo bash /tmp/repair-rathole.sh
```

脚本只替换 `/usr/local/bin/rathole` 并重启 `rathole-server.service`，不修改配置、令牌、防火墙或其他业务。

## 注意

- 需已有 `curl`、`openssl`、`tar`、`unzip`（Windows 可用 PowerShell 解压）；脚本不会自动安装系统软件包。
- Windows 原生使用 Git Bash/MSYS2（管理员）；WSL 按 Linux 处理并要求 systemd。
- macOS arm64 上 rathole 官方 v0.5.0 仅有 x86_64 包，需要 Rosetta 2。
- 本仓库不包含 `inventory.json`、`build*/`、`.deploy/` 等含真实密钥或服务器信息的文件。
