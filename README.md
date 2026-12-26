# Gullix OpenWrt 客户端（OpenWrt 25.12 + LuCI，apk 包）

> **上游项目**：[Gullix-Development-Team/Gullix](https://github.com/Gullix-Development-Team/Gullix)
> （Go 网络核心 + 本机 TLS gRPC 控制接口，默认 `127.0.0.1:9000`）
>
> **官网控制台**：<https://2t2t.top>（签发 `GX1-` 专属激活 Key，地址固定，只读展示）
>
> 本仓库是在上游核心之上，为 **OpenWrt 25.12** 打造的路由器端客户端：
> LuCI 中文界面 + 原生 apk 包（纯原生运行，**不使用 Docker**）。

---

## 安装方式

### 一键安装（推荐）

路由器上直接执行（自动识别架构 → 拉取最新发布 → apk 安装 → 自启 → 启动）：

```sh
curl -fsSL https://raw.githubusercontent.com/rugayen/gullix-openwrt/main/scripts/install.sh | sh
```

脚本逻辑：识别 `uname -m` 架构（x86_64→amd64 / aarch64→arm64 / armv7*→armv7 / i386→x86）
→ 取 GitHub 最新 release tag（跟随上游）→ **从 release 资产清单里读出真实包名**（清单为准，
不写死版本号与修订号）→ `apk add --allow-untrusted` → 显式补一次防火墙规则 → 检查/补装 `luci-lua-runtime`
→ `uci set gullix.enabled='1'` + `init.d enable/start`。

> apk 只在「包版本变化」时才执行包内 `.post-install`；同版本覆盖安装不会跑，
> 所以一键安装脚本在 `apk add` 之后会再显式调用一次 `firewall.sh add`（幂等）。
> 下载环节按「GitHub 直链 → GitHub API 资产接口 → 本机 openclash/clash 代理」逐档兜底，
> 挂了代理的路由器通常只有 API 通道是通的。

### 手动安装

从 [Releases](https://github.com/rugayen/gullix-openwrt/releases) 下载对应架构的包，
再在路由器上执行：

```sh
# 版本号见最新 release（跟随上游），架构按路由器实际选择
# 包文件名直接用上游产品版本号（如 26.3.0），修订号 rN 只在 apk 内部版本里
apk add --allow-untrusted gullix-bridge_<ver>_<arch>.apk
apk add --allow-untrusted luci-app-gullix_<ver>_all.apk
apk add --allow-untrusted luci-lua-runtime luci-compat   # LuCI 26.x 兼容层（精简固件需要）
/usr/share/gullix/firewall.sh add                        # 同版本覆盖安装时 apk 不跑 post-install，手动补一次
uci set gullix.@gullix[0].enabled='1'
uci commit gullix
/etc/init.d/gullix enable
/etc/init.d/gullix start
```

> 离线安装：把两个 `.apk` scp 到路由器再 `apk add --allow-untrusted ./xxx.apk`。
> 本项目包**未签名**（没有 OpenWrt 官方私钥），必须带 `--allow-untrusted`。

安装完成后 LuCI 入口：**服务 → Gullix**（仪表盘 / 设备 / 服务 / 设置）。

---

## 组成

```
gullix-openwrt/
├── files/                    # 安装到路由器的文件
│   ├── etc/init.d/gullix     # procd 服务脚本（core + bridge）
│   ├── etc/config/gullix     # UCI 配置
│   └── usr/share/gullix/     # firewall.sh + .post-install / .pre-deinstall
├── luci-app-gullix/          # LuCI 应用包（独立 apk）
│   ├── luasrc/controller/gullix.lua       # 菜单注册 + 页面 + POST 动作
│   └── luasrc/view/gullix/                # 总览 / 设备 / 服务 / 设置
│   │   ├── style.inc.htm                   # 共享样式表（仿官方客户端视觉规范）
│   │   └── nav.inc.htm                     # 共享顶部子导航
├── bridge/                   # HTTP→gRPC bridge（Go），LuCI 经它访问核心
│   ├── main.go               # TLS + x-gullix-key 鉴权的真实 gRPC 客户端
│   ├── account.go            # 官网账号激活：challenge → 签名 → activate → 写凭据
│   ├── pb/                   # 上游生成好的 protobuf 绑定（JettyNat.CoreEngine）
│   └── proto/core_api.proto  # 上游 proto 原文
├── scripts/
│   ├── apk-tools.sh          # 获取带 mkpkg 的 apk-tools v3（源码编译 / 预编译兜底）
│   ├── build-apk.sh          # 产出原生 .apk（ADB 格式）
│   ├── verify-apk.sh         # 用 OpenWrt 官方 apk 实装校验
│   ├── ci-build.sh           # 构建 + 校验全流程
│   └── install.sh            # 路由器端一键安装
└── .github/workflows/build.yml  # GitHub Actions 多架构构建
```

架构：**LuCI（Lua）→ HTTP/JSON（`127.0.0.1:8787`）→ bridge（Go）→ gRPC over TLS（`127.0.0.1:9000`）→ Gullix 核心**。

## LuCI 功能

界面**对齐官方 Gullix Linux / Windows 客户端（Flutter）**的布局与配色，全中文：

| 页面 | 对应客户端页 | 内容 |
|---|---|---|
| **总览** | Overview | 渐变「核心卡片」（运行状态 / 节点名 / 节点标识 / 核心版本 / 启停）、网络概况（在线设备 / 活跃服务 / 连接数 / 转发数 / 网络诊断）、我的设备、快捷访问、服务控制、防火墙与安全 |
| **设备** | Devices | 「通过公钥连接设备」说明面板、全部/在线/离线筛选 + 关键字搜索、设备卡片（名称 / 地址 / 信任状态 / 延迟 / 转发数 / 公钥） |
| **服务** | Services | 「我正在访问 N」/「我发布的服务 N」两栏、访问中的服务与本机发布的服务列表、协议 / 本机地址 / 对端信息 |
| **设置** | Settings | **账号与专属 Key**（未激活：导入官网 GX1- 激活 Key；已激活：账号信息 / 验证绑定 / 同账号设备 / 退出并解绑）、这台设备（公钥复制 / 节点名 / 数据目录）、核心与信任（本地核心状态 / 核心版本 / 重启核心 / 网络诊断 / 防火墙开关）、运行方式（开机自启开关 / IPv6 说明）、核心参数（节点名 / 端口 / 数据目录 / 日志级别）、页尾（核心版本 `Gullix <版本> <平台>` / 固定官网地址） |

其它交互：

- **服务控制**：启动 / 停止 / 重启按钮（POST + CSRF token，调用 `/etc/init.d/gullix`）
- **自启动开关**：设置页一键切换，同时写 UCI `enabled` 与 `/etc/init.d/gullix enable|disable`
- **防火墙规则**：总览页与设置页均可添加/移除；安装 luci 包自动添加，卸载自动删除
- **自动刷新**：总览页每 5 秒拉一次 `/api/status` 刷新统计数值

视觉规范取自官方客户端：主色 `#3778EE`、强调绿 `#23A77C`、正文 `#202B42`、次要 `#8995AA`，
卡片圆角 18px、指标字号 30px、状态胶囊 7px 圆角；并提供跟随 LuCI 主题切换的深色模式
（依据主题写在 `<html data-darkmode>` 上的属性，右上角主题按钮或系统偏好切到深色时自动生效）。

## 导入官网专属激活 Key（GX1-）

Gullix 官网签发的**专属激活 Key**（形如 `GX1-` + 64 位十六进制，共 68 个字符）用来把这台路由器
绑定到你的 Gullix 账号，绑定后**同一账号下的设备会自动互信**（无需再逐台抄公钥）。

LuCI 路径：**服务 → Gullix 点对点网络 → 设置 → 账号与专属 Key**

1. 在官网控制台生成 / 复制专属 Key；
2. 粘贴到「导入专属 Key」输入框，点「导入并激活」；
3. 页面顶部出现绿色提示「激活成功，账号 xxx 已绑定本机」，卡片右上角状态标签变为 **● 已激活**，
   并显示账号名、设备名与激活时间；
4. 想确认绑定仍然有效，点「验证绑定」，会返回「绑定有效，账号 xxx · 激活于 …」；
5. 想解除绑定，点底部的「**退出并解绑**」（红色主按钮），点击后删除本机 `account.json`、
   把设备名恢复成不带 `#账号` 后缀的形式，并重启核心。本机自此不再与该账号关联。

账号卡片按状态切换两种形态（互斥渲染，不会同时出现）：

| 状态 | 卡片右上角 | 专属区内容 |
|---|---|---|
| 未激活 | ● 未激活 | 「官网账号与激活」行（带「打开官网 ↗」）+「导入专属 Key」输入框 +「导入并激活」/「前往控制台获取」 |
| 已激活 | ● 已激活 | 账号信息行（带「验证绑定」）+「同账号设备」行（自动互信）；**不再显示 Key 输入框**，底部主按钮换成红色的「退出并解绑」 |

失败时页面顶部显示红色提示（Key 格式不对、官网拒绝、网络不通等），不会留下半成品状态。

> **关于「退出并解绑」的范围**：官网页面目前**没有**对外的设备撤销接口
> （`/api/device/deactivate`、`/api/device/unbind` 等路径一律返回 405），
> 所以这里的解绑是**本地解绑**：清掉本机的激活凭据并恢复设备名。
> 官网控制台里那条设备记录需要另行在网页上手动删除。

### 底层做了什么

LuCI 本身没有账号体系，这段链路在 bridge 里按上游 `Gullix-core` 的账号客户端协议复刻：

| 步骤 | 动作 |
|---|---|
| 1 | `POST {portal}/api/device/challenge`，带上 Key 与本机公钥，换取一次性挑战码 |
| 2 | 用 `<data-dir>/config/core.ini` 的 `[KeyConfig] PrivateKey` 对挑战码做 Ed25519 签名 |
| 3 | `POST {portal}/api/device/activate`，提交 Key、公钥、设备名、挑战码与签名，换回账号与 token |
| 4 | 把凭据写入 `<data-dir>/config/account.json`（权限 0600），并把 `[CommonConfig] name` 更新为 `设备名#用户名` |
| 5 | 核心按 `account.json` 上报绑定关系，同账号设备在 30s 内互相发现 |

对应接口：`GET /api/account`（状态）、`POST /api/account/activate`（导入 Key）、
`POST /api/account/verify`（校验绑定）、`POST /api/account/deactivate`（退出并解绑）。

官网地址**固定**为 <https://2t2t.top>，只在设置页底部只读展示，不提供修改框，
UCI 里也没有 `portal_url` 选项。

### 节点名称怎么改才真的生效

设备显示名写在数据目录的 `config/core.ini` 里（`[CommonConfig] name`），
LuCI 上看到的「节点名称」直接读的是**核心实际生效的值**（通过 bridge 调核心的
`GetVersion` / 配置接口取回），不是 UCI 里的缓存。

在设置页「核心参数 → 节点名称」改名时：

1. 先校验长度（≤ 64 字符）与非法字符（不能含 `| = [ ] ;`）；
2. 通过 `POST /api/node/name` 写进 `core.ini`；
3. **写成功之后**才同步写 UCI `node_name`，并重启核心使其生效；
4. 若已激活，名字会保留 `#账号` 后缀（与上游 `devicename.Tagged` 规则一致），
   `#` 会被转义成反引号形式，避免被 ini 当成注释截断。

改完刷新页面，「这台设备」与「核心参数」里显示的都是新名字。
服务启动时还会把 UCI 的 `node_name` 再同步一次到 `core.ini`（保留 `#账号` 后缀），
保证手工改过文件的情况也能收敛。

> **官网登记的名字不会覆盖本机名字。** 官网按「这台设备**首次激活时**登记的名字」
> 保存设备记录，`/api/device/activate` 与 `/api/device/validate` 的响应里都会回传它。
> 如果直接拿回传值写 `core.ini`，那么用户在设置页改好名字后，
> 点一次「验证绑定」名字就会被官网的旧记录冲掉（实测本机曾被冲成 `HOME`），
> 下一轮激活还会把这个旧名再发回官网，形成死循环。
> 现在**以本机名字为准**：官网名只在本地还没有名字时才采用，
> 并以 `portal_name` 一并返回，页面在两者不一致时会提示
> 「官网记录的设备名为 X，本机保留 Y」，但不会覆盖本机名称。

> **数据目录必须放在持久化分区。** 节点身份（密钥对）和账号凭据都存在数据目录下，
> 而 OpenWrt 的 `/var` 是 tmpfs 内存盘，重启就丢。本项目默认数据目录为 `/etc/gullix`（overlay 持久化），
> 从旧版本升级时会自动把 `/var/lib/gullix` 里的身份与凭据迁移过来，无需重新导入 Key。
> 在设置页把数据目录改成 `/var/...` 或 `/tmp/...` 会被拒绝并提示原因。

## LuCI 26.x 适配要点（踩过的坑）

OpenWrt 25.12 / ImmortalWrt 25.12 的 LuCI 已换成 **ucode 内核**（LuCI 26.x），老式 Lua 应用要跑在
`luci-lua-runtime` + `luci-compat` 兼容层上，规则和 23.05 不一样：

| 事项 | 老写法（会 500） | 本项目写法 |
|---|---|---|
| 控制器结构 | 顶层直接 `entry()` | `module("luci.controller.gullix", package.seeall)` + `index()` 内 `entry()` |
| CBI 类 | `SimpleForm(...)` / `Map(...)` 裸调用 | `require "luci.cbi"` 后使用；本项目改用普通表单，避开兼容层差异 |
| 模板渲染 | `http.include("gullix/status")` | `require("luci.template").render("gullix/status", scope)` |
| 菜单 | `menu.d/*.json`（会与控制器打架） | 只用控制器 `entry()` 注册（`服务 → Gullix`） |
| 写操作 | GET 链接 | `post(...)` 动作 + 表单里的 `token`（CSRF） |
| 模板输出 | 以为 `<%= %>` 会转义 | **不转义**，要转义得显式 `pcdata(x)`；`<%: ... %>` 反而是字面文本 |
| GET 参数 | `http.formvalue()` 读查询串 | 兼容层不解析 GET 查询串，需自己读 `http.getenv("QUERY_STRING")` |
| 变量命名 | 随意取名 | **`filter` 等 Lua 内置函数名会被全局覆盖**，scope 变量要避开（如 `dev_filter`） |
| 共享片段 | `include "x"` | 片段文件名要带扩展名：`include "gullix/style.inc"` → `style.inc.htm` |
| 跳转地址 | `http.redirect("admin/services/x")` 以为会自动补前缀 | **不会补**，相对路径会跳到 404；用 `disp.build_url()` 生成绝对路径 |
| 结果提示 | 依赖 session 闪存提示 | 兼容层**没有 session**，把结果放进重定向查询串 `?gx_msg=ok&gx_text=…`，页面用 `QUERY_STRING` 取回 |
| 表单 CSRF 字段 | `sysauth` | 实际是 `name="token"` |
| 数据目录 | 默认 `/var/lib/...` | OpenWrt 的 `/var` 是 tmpfs，**重启即丢**；默认改用 `/etc/gullix` 并自动迁移旧数据 |

> 关键点：**任何控制器在 `require` 阶段抛错，会让整个 LuCI（含登录页）返回 500**。
> 所以控制器里所有 `require` 都放在函数体内，`index()` 里只做 `entry()` 注册。

## 包形态说明（重要）

- OpenWrt 25.12 的包管理器是 **apk-tools v3**，包文件为 `.apk`，安装命令 `apk add`。
- **OpenWrt 25.12 的 `.apk` 是 ADB 格式**（文件头 `ADBd`），不是 Alpine 早期那种 tar.gz + `.PKGINFO`。
  手工打 tar 包一定会报 `v2 package format error` / `file format is invalid or inconsistent`。
- 本项目用 **apk-tools v3 的 `apk mkpkg`** 产出原生包（`apk-tools` 版本与 OpenWrt 25.12 内置的 **3.0.5** 对齐）。
- 包版本 = `<上游产品版本>-r<修订号>`：版本主体跟随上游，修订号按「自研内容 + 上游版本」的
  内容哈希派生（内容不变则修订号不变，内容变了才会变）。这样 apk 才会把内容更新识别成
  「升级」，正常执行包内的 `.post-install` / `.pre-deinstall`（防火墙规则安装/卸载）。
  修订号**只增不减**：若新算出的哈希值比上次发布的修订号小，则取「上次 + 1」，
  避免 apk 把新包显示成 `Downgrading`（内容其实是新的）。
- **上游有两套版本号，不能混用**（实测自上游 release 资产名）：

  | 上游 tag | 产品完整版本（页面 / 包名） | node 核心包版本（下载用） |
  |---|---|---|
  | `v26.3` | `26.3.0` | `26.3` |
  | `v26.2.1` | `26.2.1` | `26.2.1` |
  | `v26.2` | `26.2.0` | `26.2` |

  CI 从上游 release 的资产名里解析出产品版本（正则只匹配 `Gullix-<数字版本>-` 前缀，
  天然排除 `Gullix-node-` / `Gullix-TUI-` / `Gullix-Lighthouse-` / `Gullix-V3S-`），
  node 包版本同理解析；解析不到就退回 tag 版本，流水线不会卡死。
- **发布出去的包文件名直接用上游产品版本号**（不带任何前缀）：
  `gullix-bridge_26.3.0_arm64.apk` / `luci-app-gullix_26.3.0_all.apk`。
  上游发新版后版本号自动跟着变（`26.3.1` / `26.4.1` / `27.0` …），资产名与上游版本一一对应。
  apk 的**内部版本**是 `26.3.0-rN`，其中的 `rN` 是**包修订号**（与上游版本无关）：
  修订号只写在包内、不写进文件名 —— 修订号每次内容变化都会变，
  写进文件名会让「同一个版本的下载链接」不停失效。
  内部版本保留 `-rN`，所以升级判定、防火墙安装/卸载脚本全都照常工作
  （把 `gullix-bridge_26.3.0_arm64.apk` 改名成 `gullix-bridge_26.3.0-r580_arm64.apk` 后
  `apk add` 依然认得出 `gullix-bridge-26.3.0-r580`）。
- **LuCI 页面上的核心版本**显示为 `Gullix <上游产品版本> <平台架构>`，例如
  `Gullix 26.3.0 linux/arm64`。版本与平台在编译 bridge 时注入：
  `-ldflags "-X main.version=<产品版本> -X main.platform=linux/<arch>"`。
  核心自报的 build 版本（如 `v0.1.0-dev+g2ca1cdf`）另外放在「核心构建」一栏，仅供排障。
- 打包前把暂存目录 `chown 0:0`：apk v3 的 ADB 格式会记录文件 uid/gid，
  否则装到设备上会变成 `nobody:nogroup`（目录权限失效，脚本跑不起来）。
- 所有包在发布前都会用 **OpenWrt 25.12 官方 apk（apk-tools 3.0.5，从 x86/64 rootfs 里取出）真实安装一遍**，
  装不上就不会发布；校验还会检查文件属主是 `root:root`（否则装到设备上会变成 `nobody:nogroup`）。
- 本项目为**纯原生 apk 包**：核心 + bridge 直接跑在路由器上（procd 托管），**不使用 Docker**。

## 防火墙

OpenWrt 25.12 用 **fw4（nftables）**，`/etc/firewall.d/*.include` 这种 iptables 语法的 include 段
fw4 根本不认（会报 `specifies unknown option 'name'`）。因此本项目统一用 **UCI rule 段**，
由 `/usr/share/gullix/firewall.sh` 幂等管理：

| 段名 | 作用 |
|---|---|
| `gullix_bridge` | LAN → 桥 HTTP 端口（默认 8787） |
| `gullix_p2p` | WAN → 核心 P2P 监听端口（默认 5502，tcp+udp） |
| `gullix_control` | WAN → 核心 gRPC 控制端口（默认 9000，REJECT） |

脚本会先探测区域是否存在（`lan` / `wan`），区域不存在就不建对应规则，避免 fw4 整条跳过。
安装 luci 包时 `.post-install` 自动添加，卸载时 `.pre-deinstall` 自动删除；
一键安装脚本在 `apk add` 之后还会显式补一次（同版本覆盖安装时 apk 不会执行包内脚本）。

## 构建（自动跟随上游）

版本号**自动跟随上游** [Gullix-Development-Team/Gullix](https://github.com/Gullix-Development-Team/Gullix) 的最新 release，无需手动维护：GitHub Actions **每 2 小时**检查上游 + `workflow_dispatch` 手动触发，取上游 tag 与资产名里解析出的产品版本 → 交叉编译 bridge（注入 `-X main.version=<产品版本> -X main.platform=linux/<arch>`）→ 下载上游 `Gullix-node-<node版本>-linux-<arch>.tar.gz` 取核心二进制 → `apk mkpkg` 打 ADB 包 → **用 OpenWrt 官方 apk 实装校验** → 发布 Release（tag 与上游同名，资产覆盖更新）。

**不需要 OpenWrt SDK**：bridge 是纯 Go 静态二进制（`CGO_ENABLED=0`），LuCI 是纯 Lua 文件，
核心二进制直接取上游 release。SDK 唯一不可替代的场景是**为 OpenWrt 交叉编译原生代码**
（musl libc / 内核头 / 工具链），本项目不需要。

宿主机手动构建：

```sh
VER=26.3        # 上游 node 包版本（tag 去 v），用于下载 Gullix-node-<VER>-linux-<arch>.tar.gz
PRODUCT_VER=26.3.0   # 上游产品完整版本，用于包名 <版本>、apk 内部版本与页面显示
export ARCHS="amd64 arm64 armv7 x86"
# 1) 交叉编译 bridge（注入版本与平台）
for a in amd64 arm64; do
  CGO_ENABLED=0 GOOS=linux GOARCH=$a go build -C bridge -trimpath \
    -ldflags "-X main.version=$PRODUCT_VER -X main.platform=linux/$a" -o "../bin/gullix-bridge-$a" .
done
# 2) 构建 + 校验（会自动获取 apk-tools v3 并用 OpenWrt 官方 apk 验包）
VER=$VER PRODUCT_VER=$PRODUCT_VER ARCHS="$ARCHS" ./scripts/ci-build.sh
```

`ci-build.sh` 依次尝试两种 apk-tools 来源（源码编译 v3.0.5 → Alpine edge 预编译静态版），
谁产出的包能通过 OpenWrt 官方 apk 校验就用谁的产物；两个都不通过则直接失败、不发布。

> bridge 用到的 protobuf 绑定已经生成好放在 `bridge/pb/`，CI 只需要 `go build`，不需要装 protoc。

### 发布包里不会带激活 Key

官网激活 Key（`GX1-` + 64 位十六进制）是**账号凭据**，绝不会出现在 GitHub Release 里。
CI 在发布前有三道拦截：

| 关口 | 做什么 |
|---|---|
| 源码级 | `scripts/check-no-activation-key.sh` 全量扫描仓库（`.git` / 构建目录除外），命中即中止 |
| 产物级（原始字节） | 扫描 `release/*.apk` 本身 |
| 产物级（安装后的真实内容） | apk v3 是 ADB 私有压缩格式，直接 grep 扫不进包内；校验步骤已用 OpenWrt 官方 apk 把包装进 rootfs，扫描那棵解包后的目录，等于扫「设备上真正会落地的内容」 |

命中时只打印脱敏后的位置（`GX1-<REDACTED>`），不会把真 Key 抄进 CI 日志。

Key 只在你自己的设备上手动粘贴：LuCI 设置页 →「账号与专属 Key」→ 粘贴 → 「导入并激活」。

## 桥与核心的通信约定（与上游一致）

- 控制接口：上游 `JettyNat.CoreEngine`（`core_api.proto`），默认 `127.0.0.1:9000`
- 传输安全：核心自签内存证书，导出到 `<data-dir>/config/control-cert.pem`（SAN: `localhost` / `127.0.0.1`）
  → 客户端把它当 RootCA，`ServerName=localhost`，TLS ≥ 1.2
- 鉴权：每次调用带 metadata `x-gullix-key` = `<data-dir>/config/core.ini` 的 `[KeyConfig] PassKey`
- 核心初始化：`gullix-init -dir <数据目录> -name <节点名>`（注意是 `-dir`，不是 `--data-dir`）
- 核心运行：`gullix-core -data-dir <数据目录> -no-pause`

## 推送到自己的 GitHub

```sh
cd gullix-openwrt
git init -b main
git add .
git commit -m "gullix openwrt 25.12 client + luci"
git remote add origin git@github.com:<你的用户名>/gullix-openwrt.git
git push -u origin main
```

> 注意：Gullix 核心为 AGPL-3.0，衍生分发需遵守 AGPL；本仓库代码按同许可发布。
