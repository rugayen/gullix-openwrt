# Gullix OpenWrt 客户端（OpenWrt 25.12 + LuCI，apk 包）

> **上游项目**：[Gullix-Development-Team/Gullix](https://github.com/Gullix-Development-Team/Gullix)
> （Go 网络核心 + 本机 TLS gRPC 控制接口，默认 `127.0.0.1:9000`）
>
> **官网控制台**：<https://2t2t.top>（签发 `GX1-` 专属激活 Key）
>
> **本项目**：在上游核心之上，为 **OpenWrt 25.12** 打造的路由器端客户端 ——
> LuCI 中文界面 + 原生 apk 包（核心与 bridge 直接跑在路由器上，**不使用 Docker**）。

---

## 安装方式

### 一键安装（推荐）

路由器上直接执行：

```sh
curl -fsSL https://raw.githubusercontent.com/rugayen/gullix-openwrt/main/scripts/install.sh | sh
```

脚本自动完成：识别架构（x86_64→amd64 / aarch64→arm64 / armv7*→armv7 / i386→x86）
→ 取最新 release 并**从资产清单里读出真实包名**（不写死版本号）→ `apk add --allow-untrusted`
→ 补装防火墙规则 → 检查/补装 `luci-lua-runtime` → 开机自启 + 启动服务。

> 下载环节按「GitHub 直链 → GitHub API 资产接口 → 本机 clash 代理」逐档兜底，
> 挂了代理的路由器通常只有 API 通道是通的。

### 手动安装

从 [Releases](https://github.com/rugayen/gullix-openwrt/releases) 下载对应架构的包，在路由器上执行：

```sh
apk add --allow-untrusted gullix-bridge_<ver>_<arch>.apk
apk add --allow-untrusted luci-app-gullix_<ver>_all.apk
apk add --allow-untrusted luci-lua-runtime luci-compat   # LuCI 26.x 兼容层（精简固件需要）
/usr/share/gullix/firewall.sh add                        # 同版本覆盖安装时 apk 不跑 post-install，手动补一次
uci set gullix.@gullix[0].enabled='1'
uci commit gullix
/etc/init.d/gullix enable
/etc/init.d/gullix start
```

> `<ver>` 是上游产品版本号（如 `26.3.0`），`<arch>` 取 `amd64` / `arm64` / `armv7` / `x86`。
> 离线安装：把两个 `.apk` scp 到路由器再 `apk add --allow-untrusted ./xxx.apk`。
> 本项目包**未签名**（没有 OpenWrt 官方私钥），必须带 `--allow-untrusted`。

安装完成后 LuCI 入口：**服务 → Gullix**（仪表盘 / 设备 / 服务 / 设置）。

---

## 功能

界面**对齐官方 Gullix Linux / Windows 客户端（Flutter）**的布局与配色，全中文：

| 页面 | 内容 |
|---|---|
| **总览** | 渐变核心卡片（运行状态 / 节点名 / 节点标识 / 核心版本 / 启停）、网络概况（在线设备 / 活跃服务 / 连接数 / 转发数 / 网络诊断）、我的设备、快捷访问、服务控制、防火墙与安全 |
| **设备** | 「通过公钥连接设备」说明面板、全部/在线/离线筛选 + 关键字搜索、设备卡片（名称 / 地址 / 信任状态 / 延迟 / 转发数 / 公钥） |
| **服务** | 「我正在访问 N」/「我发布的服务 N」两栏、服务列表与对端信息（协议 / 本机地址 / 对端） |
| **设置** | 账号与专属 Key、这台设备（公钥复制 / 节点名 / 数据目录）、核心与信任（状态 / 版本 / 重启核心 / 网络诊断 / 防火墙开关）、运行方式（开机自启 / IPv6 说明）、核心参数（节点名 / 端口 / 数据目录 / 日志级别） |

其它交互：服务启停/重启按钮、自启动开关（同步写 UCI 与 init.d）、防火墙规则增删（安装 luci 包自动添加、卸载自动删除）、总览页每 5 秒自动刷新统计。

视觉规范取自官方客户端：主色 `#3778EE`、强调绿 `#23A77C`、正文 `#202B42`、次要 `#8995AA`，
卡片圆角 18px、状态胶囊 7px 圆角；并支持跟随 LuCI 主题的深色模式。

## 账号与专属 Key（GX1-）

官网签发的**专属激活 Key**（`GX1-` + 64 位十六进制）把这台路由器绑定到你的 Gullix 账号，
绑定后**同一账号下的设备自动互信**（无需逐台抄公钥）。

LuCI 路径：**服务 → Gullix 点对点网络 → 设置 → 账号与专属 Key**

1. 在官网控制台生成 / 复制专属 Key；
2. 粘贴到「导入专属 Key」输入框，点「导入并激活」；
3. 顶部出现绿色提示，卡片右上角状态标签变为 **● 已激活**，并显示账号名、设备名与激活时间；
4. 「验证绑定」可随时确认绑定是否仍然有效；
5. 「退出并解绑」删除本机 `account.json`、把设备名恢复成不带 `#账号` 后缀的形式，并重启核心。

账号卡片按状态互斥渲染：

| 状态 | 卡片右上角 | 专属区内容 |
|---|---|---|
| 未激活 | ● 未激活 | 「官网账号与激活」行（带「打开官网 ↗」）+「导入专属 Key」输入框 +「导入并激活」/「前往控制台获取」 |
| 已激活 | ● 已激活 | 账号信息行（带「验证绑定」）+「同账号设备」行（自动互信）；**不显示 Key 输入框**，底部主按钮换成红色「退出并解绑」 |

失败时页面顶部显示红色提示（Key 格式不对、官网拒绝、网络不通等），不会留下半成品状态。

> **「退出并解绑」是本地解绑**：官网目前没有对外的设备撤销接口（相关路径一律 405），
> 官网控制台里那条设备记录需要另行在网页上手动删除。
>
> **数据目录必须放在持久化分区**：节点身份与账号凭据都在数据目录里，而 OpenWrt 的 `/var`
> 是 tmpfs 内存盘，重启即丢。本项目默认 `/etc/gullix`（overlay 持久化），
> 从旧版本升级时自动迁移 `/var/lib/gullix` 里的身份与凭据，无需重新导入 Key；
> 把数据目录改成 `/var/...` 或 `/tmp/...` 会被拒绝。
>
> **节点名称以本机为准**：官网保存的是「首次激活时登记的名字」，改名后不会被官网记录覆盖；
> 改名流程为校验 → 写 `core.ini` → 成功后再同步 UCI 并重启核心。

协议细节见 `bridge/account.go`（challenge → Ed25519 签名 → activate → 写凭据），
对应接口 `GET /api/account`、`POST /api/account/{activate,verify,deactivate}`。

## 设备互联（同账号互信 + 打洞 + 断线重连）

两台设备分别在不同的 NAT 后面（一个家庭宽带、一个企业网络）时要互相连上，
光有账号绑定不够，还需要三样东西同时具备：

| 要素 | 作用 | 由谁保证 |
|---|---|---|
| **灯塔** `scpu.top:5504` | 交换双方当前的公网映射地址 | `core.ini` 的 `[LighthouseConfig]`，`init.d` 启动前自动补齐 |
| **STUN** `stunserver2025.stunprotocol.org:3478` | 探测本机公网映射地址，打洞用 | `core.ini` 的 `[NetworkConfig]`，同上 |
| **同账号互信** | 允许对端接入（白名单模式） | `bridge` 定期从官网拉设备列表并写入白名单 |

上游核心自带的 `RefreshAccountPeers` 只解决「信任」，且 `autoconn` 文件**只在启动时读一次、
每个目标只尝试一次**；打洞链路又建立在 UDP 上，NAT 映射超时后核心会直接断开
（`QUIC 接受流失败: timeout: no recent network activity`）——这几件事叠加的结果是：
**双方启动时间差几秒、或链路空闲几分钟，连接就会单向失效且永不恢复。**

因此 `bridge/peers.go` 补齐了闭环，后台常驻三个任务：

| 任务 | 周期 | 做什么 |
|---|---|---|
| `peerSyncLoop` | 60 秒 | 调官网 `POST /api/device/account-peers`（challenge + Ed25519 签名）取同账号设备 → 写核心白名单（`TrustPeer`）→ 写 `config/autoconn`（**只写公钥**，让核心走灯塔发现 + 打洞，不写死会过期的 IP） |
| `keepAliveLoop` | 30 秒 | 比对当前连接与白名单，对掉线的目标重新 `ToPubKeyConnect`，带 45 秒退避避免反复打灯塔 |
| `judgeLoop` | 常驻 | 订阅 `BindConnectEvent`，对端接入请求自动放行白名单内的设备（兜底，防止白名单同步失败时被 `no online judge client` 卡住） |

LuCI 设置页的「同账号设备」区块直接列出来自官网的设备清单与在线状态，
数据源是新增的 `GET /api/account/peers`。

> 上面三个「自动补齐 / 自动维护」的前提是**本机已激活**（有官网凭据）。
> 未激活时没有同账号概念，设备只能靠 `autoconn` 里的地址行做同局域网直连。

## 防火墙

OpenWrt 25.12 用 **fw4（nftables）**，`/etc/firewall.d/*.include` 这种 iptables 语法 fw4 不认，
因此本项目统一用 **UCI rule 段**，由 `/usr/share/gullix/firewall.sh` 幂等管理：

| 段名 | 作用 |
|---|---|
| `gullix_bridge` | LAN → 桥 HTTP 端口（默认 8787） |
| `gullix_p2p` | WAN → 核心 P2P 监听端口（默认 5502，tcp+udp） |
| `gullix_control` | WAN → 核心 gRPC 控制端口（默认 9000，REJECT） |

脚本先探测 `lan` / `wan` 区域是否存在，不存在就不建对应规则，避免 fw4 整条跳过。
安装 luci 包时 `post-install` 自动添加，卸载时 `pre-deinstall` 自动删除。

## 包与版本

- OpenWrt 25.12 的包管理器是 **apk-tools v3**，包文件为 `.apk`（ADB 格式，文件头 `ADBd`），
  不是 Alpine 早期那种 tar.gz + `.PKGINFO`——手工打 tar 包一定报 `v2 package format error`。
  本项目用 `apk mkpkg` 产出原生包（apk-tools 与 OpenWrt 25.12 内置的 3.0.5 对齐）。
- **发布包文件名直接用上游产品版本号**，不带任何前缀：
  `gullix-bridge_26.3.0_arm64.apk` / `luci-app-gullix_26.3.0_all.apk`。
  上游发新版后自动跟着变，资产名与上游版本一一对应。
- **apk 内部版本**是 `26.3.0-rN`，其中的 `rN` 是**包修订号**（与上游版本无关）：
  按「自研内容 + 上游版本」的内容哈希派生，内容不变则不变、内容变了才会变，
  且**只增不减**（避免 apk 把新包显示成 `Downgrading`）。
  修订号只写在包内、不进文件名——每次内容变化都会变，写进文件名会让下载链接不停失效。
  保留 `-rN` 才能让 apk 把内容更新识别成「升级」，从而正常执行包内的
  `post-install` / `pre-deinstall`（防火墙规则安装/卸载）。
- **上游有两套版本号，不能混用**：产品完整版本（如 `26.3.0`，用于包名、页面、apk 内部版本）
  与 node 核心包版本（如 `26.3`，用于下载 `Gullix-node-<ver>-linux-<arch>.tar.gz`）。
  CI 从上游 release 资产名解析（正则只匹配 `Gullix-<数字版本>-`，天然排除
  `Gullix-node-` / `Gullix-TUI-` / `Gullix-Lighthouse-` / `Gullix-V3S-`），
  解析不到就退回 tag 版本，流水线不会卡死。
- **LuCI 页面上的核心版本**显示为 `Gullix <上游产品版本> <平台架构>`，例如
  `Gullix 26.3.0 linux/arm64`。版本与平台在编译 bridge 时注入：
  `-ldflags "-X main.version=<产品版本> -X main.platform=linux/<arch>"`。
  核心自报的 build 版本另放在「核心构建」一栏，仅供排障。
- 打包前把暂存目录 `chown 0:0`：apk v3 的 ADB 格式会记录文件 uid/gid，
  否则装到设备上会变成 `nobody:nogroup`（目录权限失效，脚本跑不起来）。
- 所有包在发布前都用 **OpenWrt 25.12 官方 apk（从官方 rootfs 里取出的 3.0.5）真实安装一遍**，
  装不上就不发布；校验还会检查文件属主是 `root:root`。

## 构建与发布

版本号**自动跟随上游**：GitHub Actions 每 2 小时检查上游 + `workflow_dispatch` 手动触发，
取上游 tag 与资产名里解析出的产品版本 → 交叉编译 bridge（注入版本与平台）→ 下载上游
`Gullix-node-<node版本>-linux-<arch>.tar.gz` 取核心二进制 → `apk mkpkg` 打 ADB 包 →
**用 OpenWrt 官方 apk 实装校验** → 发布 Release（tag 与上游同名，资产覆盖更新）。

**不需要 OpenWrt SDK**：bridge 是纯 Go 静态二进制（`CGO_ENABLED=0`），LuCI 是纯 Lua 文件，
核心二进制直接取上游 release。SDK 唯一不可替代的场景是**为 OpenWrt 交叉编译原生代码**
（musl libc / 内核头 / 工具链），本项目不需要。

宿主机手动构建：

```sh
VER=26.3            # 上游 node 包版本（tag 去 v），用于下载 Gullix-node-<VER>-linux-<arch>.tar.gz
PRODUCT_VER=26.3.0  # 上游产品完整版本，用于包名、apk 内部版本与页面显示
export ARCHS="amd64 arm64 armv7 x86"
# 1) 交叉编译 bridge（注入版本与平台）
for a in amd64 arm64; do
  CGO_ENABLED=0 GOOS=linux GOARCH=$a go build -C bridge -trimpath \
    -ldflags "-X main.version=$PRODUCT_VER -X main.platform=linux/$a" -o "../bin/gullix-bridge-$a" .
done
# 2) 构建 + 校验（自动获取 apk-tools v3 并用 OpenWrt 官方 apk 验包）
VER=$VER PRODUCT_VER=$PRODUCT_VER ARCHS="$ARCHS" ./scripts/ci-build.sh
```

`ci-build.sh` 依次尝试两种 apk-tools 来源（源码编译 v3.0.5 → Alpine edge 预编译静态版），
谁产出的包能通过 OpenWrt 官方 apk 校验就用谁的产物；两个都不通过则直接失败、不发布。
> bridge 用到的 protobuf 绑定已生成好放在 `bridge/pb/`，CI 只需 `go build`，不需要装 protoc。

### 发布包里不会带激活 Key

官网激活 Key 是**账号凭据**，绝不会出现在 GitHub Release 里。CI 在发布前有三道拦截：

| 关口 | 做什么 |
|---|---|
| 源码级 | `scripts/check-no-activation-key.sh` 全量扫描仓库（`.git` / 构建目录除外），命中即中止 |
| 产物级（原始字节） | 扫描 `release/*.apk` 本身 |
| 产物级（安装后的真实内容） | apk v3 是 ADB 私有压缩格式，直接 grep 扫不进包内；校验步骤已用 OpenWrt 官方 apk 把包装进 rootfs，扫描解包后的目录，等于扫「设备上真正会落地的内容」 |

命中时只打印脱敏后的位置（`GX1-<REDACTED>`）。Key 只在你自己的设备上手动粘贴：
LuCI 设置页 →「账号与专属 Key」→ 粘贴 →「导入并激活」。

## 桥与核心的通信约定

- 控制接口：上游 `JettyNat.CoreEngine`（`core_api.proto`），默认 `127.0.0.1:9000`
- 传输安全：核心自签内存证书，导出到 `<data-dir>/config/control-cert.pem`（SAN: `localhost` / `127.0.0.1`）
  → 客户端把它当 RootCA，`ServerName=localhost`，TLS ≥ 1.2
- 鉴权：每次调用带 metadata `x-gullix-key` = `<data-dir>/config/core.ini` 的 `[KeyConfig] PassKey`
- 核心初始化：`gullix-init -dir <数据目录> -name <节点名>`（注意是 `-dir`）
- 核心运行：`gullix-core -data-dir <数据目录> -no-pause`

## LuCI 26.x 兼容要点

OpenWrt 25.12 / ImmortalWrt 25.12 的 LuCI 已换成 **ucode 内核**，老式 Lua 应用要跑在
`luci-lua-runtime` + `luci-compat` 兼容层上，规则与 23.05 不一样。踩过的坑：

| 事项 | 老写法（会 500） | 本项目写法 |
|---|---|---|
| 控制器结构 | 顶层直接 `entry()` | `module(...)` + `index()` 内 `entry()` |
| 模板渲染 | `http.include("gullix/status")` | `require("luci.template").render("gullix/status", scope)` |
| 菜单 | `menu.d/*.json`（与控制器打架） | 只用控制器 `entry()` 注册 |
| 写操作 | GET 链接 | `post(...)` 动作 + 表单里的 `token`（CSRF） |
| 模板输出 | 以为 `<%= %>` 会转义 | **不转义**，要转义显式 `pcdata(x)` |
| GET 参数 | `http.formvalue()` | 兼容层不解析查询串，自己读 `http.getenv("QUERY_STRING")` |
| 变量命名 | 随意取名 | `filter` 等内置函数名会被全局覆盖，scope 变量要避开 |
| 共享片段 | `include "x"` | 文件名要带扩展名：`gullix/style.inc` → `style.inc.htm` |
| 跳转地址 | `http.redirect("admin/...")` | 不会补前缀，用 `disp.build_url()` 生成绝对路径 |
| 结果提示 | 依赖 session 闪存 | 兼容层**没有 session**，把结果放进重定向查询串 `?gx_msg=…` |
| 数据目录 | 默认 `/var/lib/...` | `/var` 是 tmpfs **重启即丢**，默认改用 `/etc/gullix` 并迁移旧数据 |

> 关键点：**任何控制器在 `require` 阶段抛错，会让整个 LuCI（含登录页）返回 500**。
> 所以控制器里所有 `require` 都放在函数体内，`index()` 里只做 `entry()` 注册。

## 目录结构

```
gullix-openwrt/
├── files/                        # 安装到路由器的文件
│   ├── etc/init.d/gullix         # procd 服务脚本（core + bridge）
│   ├── etc/config/gullix         # UCI 配置
│   └── usr/share/gullix/         # firewall.sh + post-install / pre-deinstall
├── luci-app-gullix/              # LuCI 应用包（独立 apk）
│   ├── luasrc/controller/gullix.lua       # 菜单注册 + 页面 + POST 动作
│   └── luasrc/view/gullix/                # 总览 / 设备 / 服务 / 设置
│       ├── style.inc.htm                   # 共享样式表
│       └── nav.inc.htm                     # 共享顶部子导航
├── bridge/                       # HTTP→gRPC bridge（Go），LuCI 经它访问核心
│   ├── main.go                   # TLS + x-gullix-key 鉴权的 gRPC 客户端
│   ├── account.go                # 官网账号激活：challenge → 签名 → activate
│   ├── peers.go                  # 同账号互信同步 + 连接保活 + 接入审批
│   ├── pb/                       # 已生成好的 protobuf 绑定（JettyNat.CoreEngine）
│   └── proto/core_api.proto      # 上游 proto 原文
├── scripts/
│   ├── install.sh                # 路由器端一键安装
│   ├── ci-build.sh               # 构建 + 校验全流程
│   ├── build-apk.sh              # 产出原生 .apk（ADB 格式）
│   ├── verify-apk.sh             # 用 OpenWrt 官方 apk 实装校验
│   ├── apk-tools.sh              # 获取带 mkpkg 的 apk-tools v3
│   └── check-no-activation-key.sh# 发布前扫描激活 Key
├── .github/workflows/build.yml   # GitHub Actions 多架构构建
├── Makefile                      # OpenWrt SDK 打包（可选的旧路径，CI 不走）
└── luci-app-gullix/Makefile      # 同上
```

架构：**LuCI（Lua）→ HTTP/JSON（`127.0.0.1:8787`）→ bridge（Go）→ gRPC over TLS（`127.0.0.1:9000`）→ Gullix 核心**。

> Gullix 核心为 AGPL-3.0，衍生分发需遵守 AGPL；本仓库代码按同许可发布。
