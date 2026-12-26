# Gullix OpenWrt 客户端（OpenWrt 25.12 + LuCI，apk 包）

参考 [Gullix-Development-Team/Gullix](https://github.com/Gullix-Development-Team/Gullix)（Go 网络核心 + 本机 TLS gRPC 控制接口，默认 `127.0.0.1:9000`）为 OpenWrt 25.12 打造的路由器端客户端。

## 组成

```
gullix-openwrt/
├── files/                    # 安装到路由器的文件
│   ├── etc/init.d/gullix    # procd 服务脚本（core + bridge）
│   ├── etc/config/gullix     # UCI 配置
│   ├── etc/firewall.d/gullix.include  # 防火墙规则（随 luci 包安装/卸载）
│   └── usr/share/gullix/     # .post-install / .pre-deinstall 生命周期脚本
├── luci-app-gullix/          # LuCI 应用包（独立 apk）
│   ├── luasrc/controller/gullix.lua       # 菜单 + JSON API + 服务控制端点
│   ├── luasrc/view/gullix/                # 页面（仪表盘含启停按钮/自启开关/防火墙）
│   ├── luasrc/model/cbi/gullix/settings.lua
│   └── root/usr/share/luci/menu.d/gullix.json
├── bridge/                   # HTTP→gRPC bridge（Go），LuCI 经它访问核心
├── scripts/
│   ├── apk-tools.sh          # 获取带 mkpkg 的 apk-tools v3（源码编译 / 预编译兜底）
│   ├── build-apk.sh          # 产出原生 .apk（ADB 格式）
│   ├── verify-apk.sh         # 用 OpenWrt 官方 apk 实装校验
│   ├── ci-build.sh           # 构建 + 校验全流程
│   └── install.sh            # 路由器端一键安装
└── .github/workflows/build.yml  # GitHub Actions 多架构构建
```

架构：LuCI（Lua）→ HTTP/JSON（`127.0.0.1:8787`）→ bridge（Go）→ gRPC（`127.0.0.1:9000`）→ Gullix 核心。

## LuCI 功能

- **仪表盘**：节点状态 / 设备信任 / 服务共享
- **服务控制**：启动 / 停止 / 重启按钮（调 `/etc/init.d/gullix`）
- **自启动开关**：勾选即 `uci set gullix.enabled` + `init.d enable`（重启生效）
- **防火墙规则**：安装 luci 包自动注册防火墙 include（`.post-install`），卸载自动删除（`.pre-deinstall`）；仪表盘也可手动添加/移除

## 包形态说明（重要）

- OpenWrt 25.12 的包管理器是 **apk-tools v3**，包文件为 `.apk`，安装命令 `apk add`。
- **OpenWrt 25.12 的 `.apk` 是 ADB 格式**（文件头 `ADBd`），不是 Alpine 早期那种 tar.gz + `.PKGINFO`。
  手工打 tar 包一定会报 `v2 package format error` / `file format is invalid or inconsistent`。
- 本项目用 **apk-tools v3 的 `apk mkpkg`** 产出原生包（`apk-tools` 版本与 OpenWrt 25.12 内置的 **3.0.5** 对齐）。
- 所有包在发布前都会用 **OpenWrt 25.12 官方 apk（apk-tools 3.0.5，从 x86/64 rootfs 里取出）真实安装一遍**，
  装不上就不会发布。
- 本项目为**纯原生 apk 包**：核心 + bridge 直接跑在路由器上（procd 托管），**不使用 Docker**。

## 在线安装（一键）

路由器上直接执行（自动识别架构 → 拉取最新发布 → apk 安装 → 自启 → 启动）：

```sh
curl -fsSL https://raw.githubusercontent.com/rugayen/gullix-openwrt/main/scripts/install.sh | sh
```

脚本逻辑：识别 `uname -m` 架构（x86_64→amd64 / aarch64→arm64 / armv7*→armv7 / i386→x86）
→ 取 GitHub 最新 release tag（跟随上游）→ 下载 `gullix-bridge_<ver>-r1_<arch>.apk` 与
`luci-app-gullix_<ver>-r1_all.apk` → `apk add --allow-untrusted` → `uci set gullix.enabled='1'`
+ `init.d enable/start`。防火墙规则随 luci 包安装自动注册。

## 部署（路由器上，手动）

```sh
# 版本号见最新 release tag（跟随上游），架构按路由器实际选择
apk add --allow-untrusted gullix-bridge_<ver>-r1_<arch>.apk
apk add --allow-untrusted luci-app-gullix_<ver>-r1_all.apk
uci set gullix.@gullix[0].enabled='1'
uci set gullix.@gullix[0].portal_url='https://2t2t.top'
uci commit gullix
/etc/init.d/gullix enable
/etc/init.d/gullix start
```

> 离线安装：把两个 `.apk` scp 到路由器再 `apk add --allow-untrusted ./xxx.apk`。
> 本项目包**未签名**（没有 OpenWrt 官方私钥），必须带 `--allow-untrusted`。

LuCI 入口：**服务 → Gullix**（仪表盘 / 设备信任 / 服务共享 / 设置）。LuCI 2（OpenWrt 25.12 默认）经 `luci-compat` 运行本 Lua 应用；如需原生 LuCI 2，把 `luasrc` 迁入 `applications/luci-app-gullix/htdocs` 体系即可，API 不变。

## 构建（自动跟随上游）

版本号**自动跟随上游** [Gullix-Development-Team/Gullix](https://github.com/Gullix-Development-Team/Gullix) 的最新 release tag（去 `v` 前缀作 pkgver），无需手动维护：GitHub Actions **每 2 小时**检查上游 + `workflow_dispatch` 手动触发，取上游版本 → 交叉编译 bridge → 下载上游 `Gullix-node-<ver>-linux-<arch>.tar.gz` 取核心二进制 → `apk mkpkg` 打 ADB 包 → **用 OpenWrt 官方 apk 实装校验** → 发布 Release（tag 与上游同名，资产覆盖更新）。

**不需要 OpenWrt SDK**：bridge 是纯 Go 静态二进制（`CGO_ENABLED=0`），LuCI 是纯 Lua 文件，
核心二进制直接取上游 release。SDK 唯一不可替代的场景是**为 OpenWrt 交叉编译原生代码**
（musl libc / 内核头 / 工具链），本项目不需要。

宿主机手动构建：

```sh
VER=26.3   # 取自上游 tag
export ARCHS="amd64 arm64 armv7 x86"
# 1) 交叉编译 bridge
for a in amd64 arm64; do
  CGO_ENABLED=0 GOOS=linux GOARCH=$a go build -C bridge -trimpath \
    -ldflags "-X main.version=$VER" -o "../bin/gullix-bridge-$a" .
done
# 2) 构建 + 校验（会自动获取 apk-tools v3 并用 OpenWrt 官方 apk 验包）
VER=$VER ARCHS="$ARCHS" ./scripts/ci-build.sh
```

`ci-build.sh` 依次尝试两种 apk-tools 来源（源码编译 v3.0.5 → Alpine edge 预编译静态版），
谁产出的包能通过 OpenWrt 官方 apk 校验就用谁的产物；两个都不通过则直接失败、不发布。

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
