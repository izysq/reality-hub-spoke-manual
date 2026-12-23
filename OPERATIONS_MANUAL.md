# 多客户端接入隧道（1 台 hub + 多台 node，最小改动手册）

> 目标：**1 台 hub（公网）** 连接 **多台 node（内网/ NAT 后）**，每台 node 通过各自的虚拟 IP 接入；node 之间不能互访。
>
> 当前设计：Xray VLESS + XTLS Vision + REALITY（外层 TCP） → rathole（反向隧道） → hub 上的 sing-box TUN（如 `10.0.0.2` → node A、`10.0.0.3` → node B）。
>
> 本手册以控制机当前工作目录的 `inventory.json` 与 `build/` 为准：当前清单只有 **1 个 node**（`client`，虚拟 IP `10.0.0.2`），所以单节点步骤可直接使用；多客户端支持已内置，清单规则见 §2.1，新增客户端见 §3.5。隧道监听端口为 **TCP 8443**（443 留给现有服务，例如 nginx，保持不动）。
>
> Hub 状态命令：`sudo wg`（§4.3），用于按客户端查看 VIP、来源 IP、在线/活跃状态、活动连接数、累计流量和最后活跃时间。需要 hub 已安装 `python3` 并启用 hub Xray 本地统计 API `127.0.0.1:10085`（§3.6）。
>
> **命令名冲突检查**：命令名 `wg` 与 WireGuard 的 `wg` 同名。安装或使用前必须先检测 `wg` 命令是否已存在（`command -v wg`）；如果已存在，**停止，不得覆盖**，由人工重新命名本命令及对应的路径/状态目录/服务单元后再继续（见 §1.3）。
>
> **`tunnel.sh` 多服务器多活与卸载**：脚本客户端维护模式可添加多个服务器配置，每个配置使用独立的本地 SOCKS（`1080+序号`）/rathole-in（`17000+序号`）和独立服务实例，配置位于 `/etc/xray/clients/<id>/`、`/etc/rathole/clients/<id>/`、`/etc/tunnel/profiles/<id>.conf`；旧版单服务器状态首次运行会自动升级。服务端/客户端维护菜单均提供“一键卸载”（输入 `UNINSTALL` 确认），菜单/提示处按 `Ctrl+C` 可退出脚本。

---

## 0. 铁律（先读，动手前必须遵守）

1. **不修改任何已有防火墙策略。**
   - 不执行 `nft add`、`nft insert`、`nft delete`、`nft flush`、`nft -f`、`iptables`、`ufw`、`firewall-cmd` 等修改规则或开关防火墙的命令。
   - 不停止、不重启、不重载 `ufw`、`firewalld`、`nftables.service` 或任何现有防火墙服务。
   - 不安装、不执行、不启用 `tunnel-firewall.service`、`tunnel-firewall-apply.sh`、`tunnel-filter.nft`。
   - 如果现有防火墙可能拦截 TCP 8443 或回环出站，**停止操作**，把只读检查结果交给人决定。
2. **不影响任何已有业务。**
   - 不停止、不重启、不改配置、不重绑端口地触碰 nginx、apache、sshd、数据库或其他现有服务。
   - 不修改现有端口占用（尤其保持 TCP 443 上的现有服务不变）；不修改系统路由、默认网关、DNS、`ip_forward`。
   - 不安装或修改全局 `/etc/sysctl.d`、`/etc/modules-load.d`、`/etc/security/limits.d`；不执行 `sysctl -w`。
   - 只新增本隧道需要的文件、配置、服务单元和 node 回环虚拟 IP；已存在的路径、用户、服务或文件若不属于本隧道，**停止操作**。
3. **无法决定就停止。**
   - 任何检查结果不明确、端口/文件/路由/用户冲突、可能影响已有业务、或需要修改防火墙才能继续时：**停止**，不要自行取舍或绕过，先报告并等待人工决定。
4. **只做必要的事。**
   - 已有 `inventory.json`/`build/` 时，不重新运行 `init_inventory.py`（会更换全部密钥），不覆盖现有 `inventory.json` 或 `build/`。
   - 除隧道连通性外，不增加额外功能、调优、扫尾清理或重启。
   - 新增客户端若需要重启 hub 隧道服务并中断现有隧道连接，必须先得到人工确认（见 §3.5）；不要把“隧道短暂断开”当作无影响。
5. **状态命令与本地统计 API。**
   - `sudo wg` 只读本地配置、`xray api` 和 `ss`，只写 `/run/wg/state.json`（0600）；不修改防火墙、路由、现有业务或 node 配置。
   - 命令需要 hub 上的 `python3`；包装脚本会自动检测，缺失时报错退出，**不要自动安装**，经人工确认后才可安装。
   - Hub Xray 状态 API 只允许监听 `127.0.0.1:10085`；不要把它改成非回环地址或为此修改防火墙。
   - 命令名 `wg` 可能与系统已有 `wg`（如 WireGuard）冲突：先执行 `command -v wg`；若已存在，停止并由人工重新命名，不要覆盖、卸载或改动已有命令。
   - 修改 `/etc/xray/config.json` 开启统计 API 后需要重启一次 `xray`，会短暂断开现有隧道连接；已有 hub 启用/更新必须按 §3.6 在人工确认的窗口执行。

### 明确禁止安装的文件

`build/` 中即使存在以下文件，也**不要安装、不要启用、不要执行**：

- `etc/nftables.d/tunnel-filter.nft`
- `usr/local/sbin/tunnel-firewall-apply.sh`
- `etc/systemd/system/tunnel-firewall.service`
- `etc/sysctl.d/99-tunnel-tuning.conf`
- `etc/modules-load.d/99-tunnel.conf`
- `etc/security/limits.d/99-tunnel.conf`

只使用配置文件和 `xray` / `rathole` / `sing-box` / `tunnel-address` 的服务单元；安装服务单元时按 §3 去掉对 `tunnel-firewall.service` 的引用。

---

## 1. 只读预检（任何一项失败都停止）

以下命令全部是只读的。先在 **hub** 和 **node** 上分别执行并记录输出；不要在预检阶段安装、启动或修改任何东西。

### 1.1 当前端口、接口、路由

**hub：**

```bash
# 现有 443 服务应当保持原样；8443、7000、10085、20001..20253 必须是空闲的
# 10085 是 wg 使用的 hub 本地 Xray StatsService API（仅 127.0.0.1）
sudo ss -lntp | grep -E ':(443|8443|7000|10085)\b' || true
sudo ss -lntp | grep -E ':(8443|7000|10085|2000[1-9]|200[1-9][0-9]|201[0-9][0-9]|202[0-4][0-9]|2025[0-3])\b' \
  && echo 'STOP: 隧道端口或状态 API 端口已被占用' || true

# 10.0.0.0/24、已规划的任何 VIP、tun0 不能已被现有业务使用
ip -4 route show | grep '10\.88\.0\.0/24' && echo 'STOP: 虚拟网段已有路由' || true
ip -4 addr show | grep '10\.88\.0\.' && echo 'STOP: 虚拟网段地址已存在' || true
ip link show tun0 2>/dev/null && echo 'STOP: tun0 已存在' || true

# TUN 设备必须已存在；不存在时不要自行 modprobe，停止并询问
ls -l /dev/net/tun || echo 'STOP: /dev/net/tun 不可用'

# 确认 REALITY target 从 hub 可达；不修改 target
# 在控制机用该命令读取后，把值填入下面的 TARGET_HOST：
#   python3 -c "import json; print(json.load(open('inventory.json'))['reality']['server_name'])"
TARGET_HOST="<target_host>"
timeout 5 bash -c "</dev/tcp/${TARGET_HOST}/443" && echo 'target tcp/443 reachable' || echo 'STOP: target unreachable'
echo | timeout 8 openssl s_client -connect "${TARGET_HOST}:443" -servername "${TARGET_HOST}" \
  -tls1_3 -alpn h2 2>/dev/null | grep -E 'Protocol  :|ALPN protocol|Verify return code'
```

`target` 必须显示 TLS 1.3 + `ALPN protocol: h2` 且证书校验正常；`node` 不需要访问 target。若不满足，停止并询问，不要自行更换 target。

**每台 node（逐台检查；虚拟 IP 换成该 node 的 VIP，例如 `10.0.0.3`）：**

```bash
# 本机隧道端口必须空闲
sudo ss -lntp | grep -E ':(1080|17000)\b' && echo 'STOP: 本地隧道端口已被占用' || true

# 虚拟 IP/网段不能与现有业务冲突
ip -4 route show | grep '10\.88\.0\.0/24' && echo 'STOP: 虚拟网段已有路由' || true
ip -4 addr show | grep '10\.88\.0\.' && echo 'STOP: 虚拟网段地址已存在' || true

# 临时测试端口也不能被现有业务占用
sudo ss -lntp | grep -E ':18080\b' && echo 'STOP: 测试端口 18080 已被占用' || true
```

每台 node 的检查结果要分别确认；其中一台失败，只停止该节点的部署，不要影响其他节点或 hub。

### 1.2 现有防火墙（只读查看，不修改）

```bash
sudo nft list ruleset 2>/dev/null || true
sudo ufw status 2>/dev/null || true
systemctl is-active ufw firewalld nftables 2>/dev/null || true
sudo iptables -S 2>/dev/null || true
```

- 如果存在任何现有防火墙规则，必须由负责人确认它**已经允许** node → hub 的 TCP 8443，且不拦截 hub 的回环通信。
- 如果规则复杂、看不懂、没有明确放行 8443，或者需要新增/修改规则才能连通：**停止操作，让人决定**。本手册不提供修改防火墙的命令。
- 不要因为 8443 当前没有监听就认定防火墙允许它；应以现有策略和人工确认为准。

### 1.3 现有文件、程序、用户冲突

在 hub 检查：

```bash
ls -l /usr/local/bin/xray /usr/local/bin/rathole /usr/local/bin/sing-box 2>/dev/null || true
ls -ld /etc/xray /etc/rathole /etc/sing-box 2>/dev/null || true
ls -l /etc/systemd/system/xray.service \
      /etc/systemd/system/rathole-server.service \
      /etc/systemd/system/sing-box.service 2>/dev/null || true
ls -l /usr/local/bin/wg \
      /usr/local/lib/wg/wg.py \
      /etc/systemd/system/wg-sampler.service \
      /etc/systemd/system/wg-sampler.timer 2>/dev/null || true
id tunnel 2>/dev/null || true
command -v python3 >/dev/null 2>&1 && python3 --version || echo 'STOP: python3 missing (ask a human before installing)'
command -v wg 2>/dev/null && echo 'STOP: wg command already exists; ask a human to choose a new name' || true
```

在 node 检查：

```bash
ls -l /usr/local/bin/xray /usr/local/bin/rathole 2>/dev/null || true
ls -ld /etc/xray /etc/rathole 2>/dev/null || true
ls -l /etc/systemd/system/xray.service \
      /etc/systemd/system/rathole-client.service \
      /etc/systemd/system/tunnel-address.service 2>/dev/null || true
id tunnel 2>/dev/null || true
```

处理规则：

- 上述路径应**全部不存在**（全新部署）；如果已经存在，且不能 100% 确认它们是本隧道之前安装的、版本正确、没有其他业务共用，**停止并询问**，不要覆盖、不要删除。
- 若确认是本隧道已安装的二进制，核对版本：Xray `26.12.22`、rathole `0.5.0`、hub 的 sing-box `1.14.10`；版本不对或来源不明就停止。
- 若 `tunnel` 用户/组已存在，先确认没有现有业务使用它；不确定就停止。不要修改已有账号属性。
- 检查所需命令和二进制是否齐全；缺少系统工具（包括 hub 的 `python3`）时**不要自行 `apt-get install`**，停止并让人决定。Hub 缺少 `python3` 时，`wg` 会报错退出，sampler 也可能失败；经人工确认后再安装 Python。
- `command -v wg` 有输出时（包括系统已安装 WireGuard 的 `wg`），**立即停止**：不得覆盖已有命令，也不要写入 `/usr/local/bin/wg`；由人工重新命名本命令，并同步替换本文对应的二进制路径、库目录、`-sampler` 服务单元和状态目录名称后再继续。

---

## 2. 多客户端规则、架构与端口

### 2.1 多客户端规则与清单（1 hub + N node）

**支持多台客户端同时连接**：1 台 hub + 最多 253 台 node（`10.0.0.2`..`10.0.0.254`）。每台 node 有独立配置、独立凭据、独立虚拟 IP；node 之间不能互访。

- 全局共享：`hub_public_ip`、hub 隧道端口 `8443`、`reality`（`server_name`、`target`、密钥对、`short_id`、`spider_x`）、hub SSH 配置。
- 每台 node 必须唯一：`name`、`virtual_ip`（`10.0.0.2`..`10.0.0.254`）、`uuid`、`rathole_token`、`socks_username`、`socks_password`。
- 自动映射：VIP 最后一段 `X` → hub 本机 rathole `127.0.0.1:(20000 + X - 1)`；例如 `.2→20001`、`.3→20002`、`.4→20003`。service key 为 `node_<name>`（`-` 转 `_`）。
- 每台 node 只部署自己的 `build/nodes/<name>/`；**绝不能把同一份 node 配置或 bundle 复制到多台 node**。
- hub 的 `xray/config.json`（`users`）、`rathole/server.toml`（各 `[server.services.node_*]`）、`sing-box/config.json`（各 socks 出站和 `/32` 路由）必须包含全部 node；新增或删除客户端都要更新 hub 配置。

**生成多节点清单（仅限全新部署，且确认不会覆盖任何已有清单/部署）：**

```bash
python3 init_inventory.py \
  --hub-ip <hub_public_ip> --server-name <target_host> \
  --hub-ssh-cidr <hub_admin_cidr> --node-ssh-cidr <node_admin_cidr> \
  --node client-a --node client-b --node client-c \
  --out inventory.json
python3 render.py inventory.json build
```

`init_inventory.py` 按 `--node` 顺序分配 `.2/.3/.4...`。**已有 `inventory.json` 或已部署任何节点时，不要运行上面的命令**；按“已有部署追加 node”处理。

**已有部署追加 node（不换现有密钥）：**

1. 备份 `inventory.json`；只在 `nodes` 数组末尾追加一个对象，**保持已有对象完全不变**。每个新 node 需要新的 UUID、token、SOCKS 口令（生成命令：`python3 -c 'import uuid; print(uuid.uuid4())'`、`openssl rand -hex 32`、`openssl rand -hex 24`）：

   ```json
   {
     "name": "client-b",
     "virtual_ip": "10.0.0.3",
     "uuid": "<uuid4>",
     "rathole_token": "<64 位 hex>",
     "socks_username": "node-client-b",
     "socks_password": "<48 位 hex>",
     "ssh_port": 22,
     "ssh_allow_cidrs": ["<允许访问该 node SSH 的 CIDR>"]
   }
   ```

   注意：`name` 全局唯一（小写字母/数字/内部 `-`，最长 32 字符）；`virtual_ip` 不能复用已有 VIP；`ssh_port` 不能是 `8443`/`7000`/`20001..20253`/`1080`/`17000`；同一节点的 `ssh_allow_cidrs` 按该节点实际管理网段填写。

2. 渲染到**新的空目录**并核对旧节点 bundle 没有变化：

   ```bash
   python3 render.py inventory.json build-v2
   diff -r build/nodes/client build-v2/nodes/client
   ```

   `diff` 必须无输出；若旧节点 bundle 有差异，说明误改了已有字段，停止并按备份恢复。检查 `build-v2/nodes/<newname>/` 已生成，且 `build-v2/hub/etc/sing-box/config.json` 含新 VIP 的路由。

3. 按 §3.5 更新 hub 并部署新 node。**更新 hub 配置需要重启 hub 的隧道服务，会短暂中断所有现有客户端的隧道连接**；只有在人工确认可接受后才能执行，否则停止等待窗口。

> 当前 `render.py` 生成的 hub Xray 配置已包含本地统计 API `127.0.0.1:10085`、`stats` 与 `statsUser*` 策略，并生成 `wg` 命令及采样单元；实际端口以生成的 `build*/hub/etc/xray/config.json` 中的 `8443` 和 node bundle 的 `vless-out.settings.port: 8443` 为准，不要修改配置端口。旧 `build/` 没有状态命令相关文件，按 §3.6 渲染并更新。

### 2.2 架构与端口（只需要记住这些）

```
node A 的本地服务 <- 127.0.0.1:1080 <- rathole 数据通道 <- hub rathole 127.0.0.1:20001
node B 的本地服务 <- 127.0.0.1:1080 <- rathole 数据通道 <- hub rathole 127.0.0.1:20002
                                                               ^
hub 本机访问 10.0.0.X:P -> sing-box TUN (10.0.0.1/24) -> 对应 SOCKS 127.0.0.1:2000X
                                                               ^
node rathole-client -> 127.0.0.1:17000 (node Xray) -> REALITY -> hub TCP 8443 (hub Xray)
```

| 位置 | 端口 / 地址 | 用途 | 是否新增 |
|---|---|---|---|
| hub | TCP 443 | 现有服务（如 nginx），**保持不动** | 否 |
| hub | TCP 8443 | 唯一隧道入口（Xray REALITY） | 是 |
| hub | 127.0.0.1:7000 | rathole 控制端口 | 是（仅本机） |
| hub | 127.0.0.1:10085 | Xray StatsService API，仅供 `wg` 查询；仅回环 | 是（仅本机） |
| hub | 127.0.0.1:20001..20253 | 各 node 的 rathole 访客入口（按 VIP 尾数映射；node 在线时才监听） | 是（仅本机） |
| hub | `tun0` / 10.0.0.1/24 | sing-box 虚拟平面；仅 TCP 到各 VIP | 是 |
| 每台 node | 127.0.0.1:1080 | node Xray SOCKS，只允许访问自身 VIP | 是（仅本机） |
| 每台 node | 127.0.0.1:17000 | node Xray 拨号入口 | 是（仅本机） |
| 每台 node | lo 上 10.0.0.X/32 | 该 node 的虚拟 IP；业务需监听该 IP 或 `0.0.0.0` | 是 |

说明：

- 只有 `hub:8443/tcp` 是新增的公网入口；不要修改现有 443 服务，也不要额外开放端口。
- 虚拟平面只支持 TCP；UDP、ICMP ping 不通是设计结果。
- 虚拟 IP 只从 **hub 本机**（或 hub 上的 SSH 端口转发）访问；不是给其他机器直接路由的网关。每台 node 的 VIP 不同，分别访问对应 VIP 即可到达对应 node。
- 本手册唯一允许新增的网络状态：每台 node `lo` 上各自的 `10.0.0.X/32`、hub 的 `tun0`（`10.0.0.1/24`）及其 `10.0.0.0/24` 直连路由。其他接口、路由、规则不动。
- `build/` 中的配置已经按上述端口生成；不要手改端口，也不要重新渲染到当前 `build/`。

---

## 3. 部署步骤（只新增、不覆盖、不碰现有业务）

以下命令逐条执行；**任何一条报错或结果不符合预期，立即停止并报告，不要继续后面的步骤**。

先把 `build/hub/` 传到 hub 的全新临时目录；每台 node 只传它自己的 `build/nodes/<name>/` 到该 node 的全新临时目录（例如 `~/tunnel-bundle/`，不要覆盖已存在目录）。当前单节点示例为 `build/nodes/client/`。不要把 `inventory.json` 复制到服务器。

### 3.1 创建 `tunnel` 用户（仅当不存在）

仅在 §1.3 确认 `tunnel` 不存在或可安全复用时执行：

```bash
getent group tunnel >/dev/null || sudo groupadd --system tunnel
id -u tunnel >/dev/null 2>&1 || sudo useradd --system --gid tunnel --no-create-home \
  --home-dir /nonexistent --shell /usr/sbin/nologin tunnel
```

### 3.2 安装二进制（仅当目标路径不存在时）

若 §1.3 显示 `/usr/local/bin` 下的对应二进制不存在，使用锁定脚本安装**仅二进制**（脚本不会修改防火墙或系统配置）：

```bash
# hub
chmod +x ~/fetch_binaries.sh
sudo ~/fetch_binaries.sh --role hub

# node
chmod +x ~/fetch_binaries.sh
sudo ~/fetch_binaries.sh --role node
```

如果任一目标二进制已存在但不是本隧道版本，或只有一个存在，**停止并询问**；不要用脚本覆盖。

### 3.3 Hub 安装配置与 systemd 单元

在 hub 的 bundle 目录（如 `~/tunnel-bundle/hub`）执行：

```bash
cd ~/tunnel-bundle/hub

# 配置文件：路径必须事先不存在；属主/权限按此设置
sudo install -D -o root -g tunnel -m 0640 etc/xray/config.json /etc/xray/config.json
sudo install -D -o root -g tunnel -m 0640 etc/rathole/server.toml /etc/rathole/server.toml
sudo install -D -o root -g root   -m 0600 etc/sing-box/config.json /etc/sing-box/config.json

# systemd 单元：只安装 xray/rathole-server/sing-box；
# 去掉对 tunnel-firewall.service 的引用，保留其他依赖顺序
for unit in xray rathole-server sing-box; do
  tmp="$(mktemp)"
  sed 's/ tunnel-firewall\.service//g' "etc/systemd/system/${unit}.service" > "$tmp"
  sudo install -D -o root -g root -m 0644 "$tmp" "/etc/systemd/system/${unit}.service"
  rm -f "$tmp"
done

# 状态命令与采样单元（只读查询，不修改防火墙/现有业务）
sudo install -D -o root -g root -m 0755 usr/local/bin/wg /usr/local/bin/wg
sudo install -D -o root -g root -m 0644 usr/local/lib/wg/wg.py /usr/local/lib/wg/wg.py
sudo install -D -o root -g root -m 0644 etc/systemd/system/wg-sampler.service /etc/systemd/system/wg-sampler.service
sudo install -D -o root -g root -m 0644 etc/systemd/system/wg-sampler.timer /etc/systemd/system/wg-sampler.timer
```

**不要安装** §0 列出的任何防火墙、sysctl、modules-load、limits 文件。安装状态命令前确认 §1.3 的 `python3` 已存在；不存在时停止并等待人工确认安装。

启动前只校验新配置：

```bash
sudo /usr/local/bin/xray run -test -config /etc/xray/config.json
sudo /usr/local/bin/sing-box check -c /etc/sing-box/config.json
```

两条都通过后，启动**仅新增的服务**：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now rathole-server.service
sudo systemctl enable --now xray.service
sudo systemctl enable --now sing-box.service
sudo systemctl enable --now wg-sampler.timer
```

定时器启动后会每 5 秒采样一次；`xray` 未就绪时采样可能短暂失败，待 `xray` active 后再确认：

```bash
systemctl is-active wg-sampler.timer
sudo wg
```

不要启动、重启、重载或修改任何现有服务（尤其不要动 443 上的 nginx 等业务）。

### 3.4 每台 Node 安装配置与 systemd 单元（每台 node 各执行一次）

只在该 node 自己的 bundle 目录（`build/nodes/<name>/`）执行；不要把 node-a 的 bundle 用于 node-b。上传到该 node 的 `~/tunnel-bundle/` 后执行（当前单节点示例也可放在 `~/tunnel-bundle/node`）：

```bash
cd ~/tunnel-bundle

sudo install -D -o root -g tunnel -m 0640 etc/xray/config.json /etc/xray/config.json
sudo install -D -o root -g tunnel -m 0640 etc/rathole/client.toml /etc/rathole/client.toml

# 只安装 node 需要的三个单元；去掉 tunnel-firewall.service 引用
for unit in xray rathole-client tunnel-address; do
  tmp="$(mktemp)"
  sed 's/ tunnel-firewall\.service//g' "etc/systemd/system/${unit}.service" > "$tmp"
  sudo install -D -o root -g root -m 0644 "$tmp" "/etc/systemd/system/${unit}.service"
  rm -f "$tmp"
done
```

**不要安装**任何防火墙、sysctl、modules-load、limits 文件；node 不需要 sing-box。

校验并启动**仅新增的服务**：

```bash
sudo /usr/local/bin/xray run -test -config /etc/xray/config.json

sudo systemctl daemon-reload
sudo systemctl enable --now tunnel-address.service
sudo systemctl enable --now xray.service
sudo systemctl enable --now rathole-client.service
```

不要把 `10.0.0.2/32`（其他节点则是各自的 `10.0.0.X/32`）加到其他接口，也不要修改 node 的默认路由或现有网卡配置。

### 3.5 已有 Hub 增加客户端（需要人工确认窗口）

**先停下确认**：新增客户端需要替换 hub 的三份配置并重启 `rathole-server`、`xray`、`sing-box`，这会短暂中断**所有现有客户端的隧道连接**（不是只影响新客户端）。若现有隧道承载业务、或无法确定能否中断：**停止，等待人工决定/维护窗口**。不修改防火墙、不停止 443 等其他业务、不改现有 node。

在人工确认后，按 §2.1 生成新 `build-v2/` 并确认旧节点 bundle 无变化，然后在 hub 执行：

```bash
# 1) 备份 hub 当前三份配置（含密钥；备份权限保持 root 可读）
TS="$(date +%Y%m%d-%H%M%S)"
sudo cp -a /etc/xray/config.json "/etc/xray/config.json.bak-$TS"
sudo cp -a /etc/rathole/server.toml "/etc/rathole/server.toml.bak-$TS"
sudo cp -a /etc/sing-box/config.json "/etc/sing-box/config.json.bak-$TS"
```

先把 `build-v2/hub/` 传到 hub 的全新临时目录（不要覆盖旧 bundle），在替换线上配置前先用**新文件路径**做校验：

```bash
cd ~/tunnel-bundle-v2/hub
sudo /usr/local/bin/xray run -test -config etc/xray/config.json
sudo /usr/local/bin/sing-box check -c etc/sing-box/config.json
```

校验通过后安装新的三份配置（只覆盖这三份本隧道配置；权限不变），再重启 hub 隧道服务：

```bash
sudo install -D -o root -g tunnel -m 0640 etc/xray/config.json /etc/xray/config.json
sudo install -D -o root -g tunnel -m 0640 etc/rathole/server.toml /etc/rathole/server.toml
sudo install -D -o root -g root   -m 0600 etc/sing-box/config.json /etc/sing-box/config.json

sudo systemctl restart rathole-server.service
sudo systemctl restart xray.service
sudo systemctl restart sing-box.service
```

然后按 §3.4 部署新 node（只部署新 node 的 `build-v2/nodes/<newname>/`，不要改现有 node），并按 §4 验证所有 VIP：旧客户端继续可用，新客户端返回预期内容。若 hub 任一服务启动失败，立即停止并报告；不要修改防火墙，必要时按现场负责人决定恢复备份配置并重启。

> 删除/移除某个已存在 node 同样需要更新 hub 配置并重启 hub 隧道服务，会影响其他客户端；本手册不自动执行，遇到此类需求停止并交给人决定。

### 3.6 已有 Hub 启用/更新状态命令（需要人工确认窗口）

已有 hub（当前 `build/` 是旧 bundle 或 `/etc/xray/config.json` 还没有 `stats` / `api` / `statsUser*`）启用 `wg` 时执行本节；全新部署直接按 §3.3 已包含状态命令，无需本节。

**先停下确认**：本节需要修改 `/etc/xray/config.json` 并**重启一次 hub 的 `xray.service`**，所有现有隧道连接会短暂断开并由节点自动重连。若现有业务不能中断或没有维护窗口：**停止，等待人工确认**。不修改防火墙、不重启 443 服务、不改 node 配置、不重启 `rathole-server` 或 `sing-box`。

1. 备份现有 hub 配置，并渲染到新的空目录（不要覆盖旧 `build/`）：

   ```bash
   TS="$(date +%Y%m%d-%H%M%S)"
   sudo cp -a /etc/xray/config.json "/etc/xray/config.json.bak-$TS"
   python3 render.py inventory.json build-v2
   ```

   确认旧节点 bundle 内容未变：

   ```bash
   for d in build/nodes/*; do
     n="$(basename "$d")"
     diff -r "$d" "build-v2/nodes/$n"
   done
   ```

   `diff` 应无输出；再看 `diff -u build/hub/etc/xray/config.json build-v2/hub/etc/xray/config.json`，应只多了 `stats`、`api`（`127.0.0.1:10085`）及 `statsUserUplink/Downlink/Online` 字段。若出现端口、用户、密钥或其他意外变化，**停止并恢复/核对清单**。

2. 把 `build-v2/hub/` 传到 hub 的全新临时目录（例如 `~/tunnel-bundle-v2/hub`），先校验新配置，再安装新配置和状态命令文件：

   ```bash
   cd ~/tunnel-bundle-v2/hub
   sudo /usr/local/bin/xray run -test -config etc/xray/config.json

   sudo install -D -o root -g tunnel -m 0640 etc/xray/config.json /etc/xray/config.json

   sudo install -D -o root -g root -m 0755 usr/local/bin/wg /usr/local/bin/wg
   sudo install -D -o root -g root -m 0644 usr/local/lib/wg/wg.py /usr/local/lib/wg/wg.py
   sudo install -D -o root -g root -m 0644 etc/systemd/system/wg-sampler.service /etc/systemd/system/wg-sampler.service
   sudo install -D -o root -g root -m 0644 etc/systemd/system/wg-sampler.timer /etc/systemd/system/wg-sampler.timer
   ```

   确认 `python3` 已存在（§1.3），并再次执行 `command -v wg` 确认没有已有 `wg` 命令冲突；若已存在则按 §1.3 停止并让人员重新命名。不要安装 nftables/sysctl/modules-load/limits 文件，不要安装 `tunnel-firewall.service`。`wg` 的命令文件若已存在，只有确认是本命令旧版本才可覆盖；否则停止询问。

3. 重启 **仅 `xray.service`** 一次，等待几秒让节点重连，再启用采样定时器并检查：

   ```bash
   sudo systemctl restart xray.service
   sleep 5
   systemctl is-active xray rathole-server sing-box
   sudo systemctl daemon-reload
   sudo systemctl enable --now wg-sampler.timer
   sudo wg
   sudo ss -lntp | grep ':10085\b' || true
   ```

   预期：`xray`/`rathole-server`/`sing-box` 均 active；`127.0.0.1:10085` 仅回环监听；`wg` 输出每个客户端的表格；原各 VIP 按 §4.2 仍可访问。若 `xray` 启动失败或旧客户端不可用：停止并报告，按现场负责人决定恢复备份 `/etc/xray/config.json` 后重启 `xray`；不要修改防火墙或重启现有业务。

---

## 4. 连通性验证（最小集）

### 4.1 进程与监听

Hub：

```bash
systemctl is-active xray rathole-server sing-box
sudo ss -lntp | grep -E ':(443|8443|7000|2000[1-9]|200[1-9][0-9]|201[0-9][0-9]|202[0-4][0-9]|2025[0-3])\b' || true
ip -br addr show tun0
ip route show 10.0.0.0/24
sudo journalctl -u rathole-server -n 60 --no-pager | grep -E 'Control channel established|Listening at 127.0.0.1:'
sudo journalctl -u xray -u rathole-server -u sing-box -n 30 --no-pager
```

每台 node（把 VIP 换成该节点自己的，例如第一台 `10.0.0.2`、第二台 `10.0.0.3`）：

```bash
systemctl is-active tunnel-address xray rathole-client
ip -4 addr show dev lo | grep '10\.88\.0\.X/'
sudo ss -lntp | grep -E ':(1080|17000)\b' || true
sudo journalctl -u xray -u rathole-client -n 30 --no-pager
```

期望：

- hub 上原有 443 服务仍在、未被重启或替换；xray 监听 `8443`，rathole 监听 `127.0.0.1:7000`；每台已上线 node 对应一个 `127.0.0.1:2000X`（如 `.2→20001`、`.3→20002`），日志出现 `Control channel established service=node_<name>` 和 `Listening at 127.0.0.1:2000X`；`tun0` 有 `10.0.0.1/24` 和 `10.0.0.0/24` 路由。
- 每台 node 上 `lo` 有各自的 `10.0.0.X/32`（不是其他 node 的 VIP）；xray 监听 `127.0.0.1:1080` 与 `127.0.0.1:17000`。
- sing-box 不出现在 `ss -lntp` 中属正常（用户态 gVisor 协议栈）；以 `systemctl is-active sing-box`、`tun0` 和路由为准。

### 4.2 端到端测试（每台 node 分别验证）

对每台 node，在该 node 上启动一个只绑定**自己 VIP** 的临时 HTTP 服务（测完立即 `Ctrl-C`）：

```bash
# 以 client 为例；其他节点替换为它的 VIP，例如 10.0.0.3
python3 -m http.server 18080 --bind 10.0.0.2
```

在 hub 上执行：

```bash
curl -sS --max-time 10 http://10.0.0.2:18080/ | head      # 第一台
# 其他 node 依次执行，例如：
# curl -sS --max-time 10 http://10.0.0.3:18080/ | head
```

每台都应返回自己的目录列表/业务内容且 `rc=0`；各 node 返回各自的服务内容，不能串到其他 node。如果某台失败，按 §5 只查该节点对应的 VIP/端口；不要通过改防火墙或重启现有业务来尝试修复。

可选确认 TCP-only（对任意 node VIP 都相同）：

```bash
ping -c 1 -W 1 10.0.0.2; echo "ping rc=$?"
```

节点 VIP 不应回复 ICMP echo（超时/100% loss 为预期）。

### 4.3 Hub 状态命令：`sudo wg`

在 hub 上执行：

```bash
sudo wg
```

输出示例（英文表头）：

```text
CLIENT    VIRTUAL IP   SOURCE IP        STATE    CONNS  UPLOAD↑   DOWNLOAD↓   LAST ACTIVE (UTC)
client    10.0.0.2    198.51.100.23    ACTIVE   1      12.4 MiB  98.2 MiB    2026-12-23 17:28:10 (3s ago)
client-b  10.0.0.3    198.51.100.23    IDLE     0      1.20 GiB  8.40 GiB    2026-12-23 17:20:01 (8m ago)
client-c  10.0.0.4    -                OFFLINE  0      0 B       0 B         2026-12-23 16:55:02 (33m ago)
```

字段含义与边界：

- **CLIENT / VIRTUAL IP**：从 hub `/etc/sing-box/config.json` 的 socks 出站和 `/32` 路由推导，与清单/节点名对应；不输出密钥。
- **SOURCE IP**：Xray 看到的 node 外侧来源 IP（通常为 NAT/公网出口 IP，**不是 node 内网 IP**）；多个来源用逗号分隔；离线显示状态文件中最后记录的来源 IP，从未见过显示 `-`。
- **STATE**：
  - `ACTIVE`：对应 `127.0.0.1:2000X` 监听存在，且有已建立的业务连接；
  - `IDLE`：监听存在（node 在线）但当前没有已建立业务连接；
  - `OFFLINE`：对应 `127.0.0.1:2000X` 监听不存在（node 未连接）。
- **CONNS**：当前已建立到该 node 的 rathole 本地端口 `127.0.0.1:2000X` 的 TCP 连接数（只统计服务端已接受侧，不含 rathole 预热的 8 条数据通道）。
- **UPLOAD↑ / DOWNLOAD↓**：Xray 按节点（email=节点名）累计的外层隧道流量：`UPLOAD↑` 为客户端→hub，`DOWNLOAD↓` 为 hub→客户端。包含 REALITY/TLS、rathole 控制/数据和心跳开销，不是业务载荷精确字节数；**Xray 重启后清零**。
- **LAST ACTIVE (UTC)**：最近一次采样观察到活动连接或实际流量增量的时间，括号内为距上次活跃的人类可读时间；由 `wg-sampler.timer` 每 5 秒采样，状态保存在 `/run/wg/state.json`（root 0600，重启清空）；无记录显示 `-`。极短且在两次采样之间完全结束的连接可能不被记录；如果命令执行时 `CONNS>0`，会立即显示 `ACTIVE` 且时间更新为当前。

辅助检查：

```bash
systemctl is-active wg-sampler.timer
sudo journalctl -u wg-sampler.service -n 20 --no-pager
sudo ss -lntp | grep ':10085\b' || true
```

`wg` 只读；`--sample` 是给定时器使用的内部模式。不要手工编辑 `/run/wg/state.json` 或 `/etc/xray/config.json` 来“修正”显示；失败时按 §5 处理。

---

## 5. 失败时的最小排查顺序

按顺序只读检查：

1. **node → hub TCP 8443**：在 node 上 `timeout 5 bash -c '</dev/tcp/<hub_public_ip>/8443'`（`<hub_public_ip>` 从控制机 `inventory.json` 的 `hub_public_ip` 读取）；失败时先查现有防火墙/云安全组/网络。若需改防火墙，**停止，交给负责人**。
2. **两端服务**：`systemctl is-active`、`journalctl -u ...`；确认没有配置校验错误、端口冲突或权限错误。
3. **控制通道**：hub 上 `sudo journalctl -u rathole-server | grep -E 'Control channel established|Listening at 127.0.0.1:2000'`；确认目标 node 的 `service=node_<name>` 与 `127.0.0.1:2000X` 出现；在该 node 上 `systemctl status rathole-client`。如果只有个别 node 异常，不要重启 hub 或影响其他 node。
4. **hub TUN 与路由**：hub 上 `ip route get <该 node 的 VIP>` 必须经过 `tun0`；并确认 `build*/hub/etc/sing-box/config.json` 中有该 VIP 的 `/32` route 和对应的 socks 出站、`xray/config.json` 的 `users` 有该 node、`rathole/server.toml` 有该 node 的 service；检查 sing-box 日志和配置校验，不要改现有路由或开启 `ip_forward`。
5. **node 本地服务**：在该 node 上确认业务确实监听自己的 `10.0.0.X:P` 或 `0.0.0.0:P`；只监听 `127.0.0.1` 的服务经 VIP 不可达是预期。
6. **权限/配置**：确认 `/etc/xray/config.json`、`/etc/rathole/*.toml` 为 `root:tunnel 0640`，`/etc/sing-box/config.json` 为 `root:root 0600`。
7. **状态命令 `wg`**（只读检查，不要为此修改防火墙）：
   - 报 `python3 not found`：先按 §1.3 停止；经人工确认后才能安装 `python3`（例如经批准的 `sudo apt-get install -y python3`），不要自动安装；装好后再重试。
   - 报 `xray api`/`command failed`/连接失败：确认 `systemctl is-active xray`、`/etc/xray/config.json` 含 `stats`、`api.listen = 127.0.0.1:10085`、`policy.levels["0"].statsUserUplink/Downlink/Online = true`，且 `ss -lntp` 有 `127.0.0.1:10085`。缺配置时按 §3.6 由人工确认维护窗口后更新；不要改防火墙或把 API 开放到非回环地址。
   - `LAST ACTIVE` 长期为 `-` 或离线后不更新：`systemctl status wg-sampler.timer wg-sampler.service`、`journalctl -u wg-sampler.service -n 50 --no-pager`；确认 timer 已 enable 且运行、`xray` API 可用。重启/启用该采样定时器只影响状态采样，不影响隧道；若状态文件损坏，停止并询问，不要删除后继续掩盖错误。
   - `SOURCE IP` 为 `-`：当前没有 Xray 在线来源记录且历史状态也没有；确认节点已在线并等待一个采样周期，核对 `statsUserOnline` 是否开启。离线节点的来源 IP 只能来自历史状态，重启后尚未采样时为 `-`。
   - 流量显示 `0 B` 或突然变小：`xray` 重启后计数器清零属正常；若从未增长且服务正常，核对 `statsUserUplink/statsUserDownlink` 及 `xray api statsquery --server=127.0.0.1:10085`。
   - `IDLE`/`OFFLINE`/`CONNS` 不符合预期：按前面 1–6 检查节点在线状态和 rathole 监听；`wg` 本身不修复隧道，不重启现有业务。

若发现配置错误需要修改、或需要更换端口/安装系统工具/调整防火墙：**停止并报告**，不要自行扩大修改范围。

---

## 6. 停止与回滚（只动新增的隧道服务）

需要停用本隧道时，只停本手册新增的单元：

Hub：

```bash
sudo systemctl disable --now wg-sampler.timer wg-sampler.service
sudo systemctl disable --now sing-box.service xray.service rathole-server.service
```

某一台 node（只影响这一台；其他 node 和 hub 继续运行）：

```bash
sudo systemctl disable --now rathole-client.service xray.service tunnel-address.service
```

说明：

- `tunnel-address.service` 停止时会从该 node 的 `lo` 移除它自己的 `10.0.0.X/32`；hub 上对应 `2000X` 监听随后消失。
- 从运行中的 hub 配置中彻底删除某台 node 需要改 hub 配置并重启 hub 的隧道服务，会影响其他客户端；先停止并交给人决定，不要自行改 hub 配置或重启 hub 服务。
- **不要**停止/重启 nginx、sshd 或其他现有业务，**不要**删除/清空/重载任何现有防火墙规则。
- 状态采样定时器是只读辅助功能：只需停用它时可执行 `sudo systemctl disable --now wg-sampler.timer wg-sampler.service`；不影响隧道本身。`/run/wg/state.json` 只含 IP/时间/字节计数，重启清空。
- 只有在确认文件是本次新增且没有其他业务共用时，才考虑删除我们安装的配置文件/unit；不确定就停止并询问。不要删除 `inventory.json`、`build/` 或不属于本隧道的文件。

---

## 7. 自动化执行者必须遵守的停止条件（汇总）

遇到以下任一情况，立即停止并把现场只读检查结果交给人决定：

- 现有防火墙规则是否放行 TCP 8443 不明确，或需要新增/修改/删除/重载任何防火墙规则。
- 8443、7000、10085、20001..20253、1080、17000、18080 已被占用（443 现有服务不算冲突，但不得改动它）。
- `10.0.0.0/24`、`tun0` 或任何计划使用的 VIP（当前或新增 node 的 `10.0.0.X`）已存在/路由冲突。
- 新增 node 的 `name`、`virtual_ip`、`uuid`、`rathole_token`、`socks_username` 与已有 node 重复，或需要修改已有 node 的凭据。
- 需要新增/删除客户端、重渲染 hub 配置、修改 hub `/etc/xray/config.json` 或重启 hub 隧道服务，而现有客户端可能正在使用隧道且尚未得到人工窗口确认。
- `/dev/net/tun` 不存在或无法读取；缺少任何所需系统工具（包括 hub 上的 `python3`；缺失时停止并等待人工确认安装，不要自动安装）。
- 目标配置/二进制/unit/user/group 或状态命令/采样单元路径已存在且来源或版本不确定。
- `command -v wg` 已存在（包括 WireGuard 的 `wg`），尚未由人工重新命名本命令及对应路径/状态目录/服务单元；不得覆盖或卸载已有 `wg`。
- 目标配置文件校验失败、`xray`/`sing-box` 配置异常，或 `wg` 所需 stats/api 配置不完整/端口 10085 冲突；需要修改这类配置或重启服务但未获人工确认。
- 现有业务依赖将要新增的端口、文件、路由或系统参数；或任何操作可能中断现有业务。
- 配置校验失败、服务启动失败、日志出现权限/认证/端口冲突错误；或新增 node 后旧 VIP 不再可用。
- 任何步骤需要安装系统包、修改内核参数、修改全局 limits/modules、修改默认路由或重启主机。

**原则：能不动的都不动；不能确定就停下让人决定。**
