# Gullix OpenWrt 客户端（OpenWrt 25.12 + LuCI，apk 包）

参考 [Gullix-Development-Team/Gullix](https://github.com/Gullix-Development-Team/Gullix)（Go 网络核心 + 本机 TLS gRPC 控制接口，默认 `127.0.0.1:9000`）为 OpenWrt 25.12 打造的路由器端客户端。

## 组成

```
gullix-openwrt/
├── Makefile                  # apk 包：gullix-core（核心 + bridge + init.d + UCI）
├── files/                    # 安装到路由器的文件
│   ├── etc/init.d/gullix    # procd 服务脚本
│   ├── etc/config/gullix     # UCI 配置
│   ├── etc/firewall.d/gullix.include  # 防火墙规则（随 luci 包安装/卸载）
│   └── usr/share/gullix/     # .post-install / .pre-deinstall 生命周期脚本
├── luci-app-gullix/          # LuCI 应用包（独立 apk）
│   ├── luasrc/controller/gullix.lua       # 菜单 + JSON API + 服务控制端点
│   ├── luasrc/view/gullix/                # 页面（仪表盘含启停按钮/自启开关/防火墙）
│   ├── luasrc/model/cbi/gullix/settings.lua
│   └── root/usr/share/luci/menu.d/gullix.json
├── bridge/                   # HTTP→gRPC bridge（Go），LuCI 经它访问核心
├── scripts/build.sh          # 构建 apk 一键脚本
└── .github/workflows/build.yml  # GitHub Actions 多架构构建
```

架构：LuCI（Lua）→ HTTP/JSON（`127.0.0.1:8787`）→ bridge（Go）→ gRPC（`127.0.0.1:9000`）→ Gullix 核心。

## LuCI 功能

- **仪表盘**：节点状态 / 设备信任 / 服务共享
- **服务控制**：启动 / 停止 / 重启按钮（调 `/etc/init.d/gullix`）
- **自启动开关**：勾选即 `uci set gullix.enabled` + `init.d enable`（重启生效）
- **防火墙规则**：安装 luci 包自动注册防火墙 include（`.post-install`），卸载自动删除（`.pre-deinstall`）；仪表盘也可手动添加/移除

## 包形态说明

- OpenWrt 25.12 包管理器为 **apk-tools**：包文件为 `.apk`，安装命令 `apk add`。
- 本项目为**纯原生 apk 包**：核心 + bridge 直接跑在路由器上（procd 托管），**不使用 Docker**。
- OpenWrt 25.12 构建系统产出的包即 `.apk`，Makefile 格式与旧版一致，仅产物后缀不同。

## 在线安装（一键）

路由器上直接执行（自动识别架构 → 拉取最新发布 → apk 安装 → 自启 → 启动）：

```sh
curl -fsSL https://raw.githubusercontent.com/rugayen/gullix-openwrt/main/scripts/install.sh | sh
```

脚本逻辑：识别 `uname -m` 架构（x86_64→amd64 / aarch64→arm64 / armv*→arm / mips*→mips）→ 取 GitHub 最新 release tag（跟随上游）→ 下载 `gullix-bridge_<ver>-1_<arch>.apk` 与 `luci-app-gullix_<ver>-1_all.apk` → `apk add` → `uci set gullix.enabled='1'` + `init.d enable/start`。防火墙规则随 luci 包安装自动注册。

## 部署（路由器上，手动）

```sh
# 版本号见最新 release tag（跟随上游），架构按路由器实际选择
apk add gullix-bridge_<ver>-1_<arch>.apk
apk add luci-app-gullix_<ver>-1_all.apk
uci set gullix.@gullix[0].enabled='1'
uci set gullix.@gullix[0].portal_url='https://2t2t.top'
uci commit gullix
/etc/init.d/gullix enable
/etc/init.d/gullix start
```

> 离线安装：把两个 `.apk` scp 到路由器再 `apk add ./xxx.apk`；联网仓库则配好 `/etc/apk/repositories` 后 `apk add gullix-core luci-app-gullix`。

LuCI 入口：**服务 → Gullix**（仪表盘 / 设备信任 / 服务共享 / 设置）。LuCI 2（OpenWrt 25.12 默认）经 `luci-compat` 运行本 Lua 应用；如需原生 LuCI 2，把 `luasrc` 迁入 `applications/luci-app-gullix/htdocs` 体系即可，API 不变。

## 构建（自动跟随上游）

版本号**自动跟随上游** [Gullix-Development-Team/Gullix](https://github.com/Gullix-Development-Team/Gullix) 的最新 release tag（去 `v` 前缀作 pkgver），无需手动维护：GitHub Actions **每 2 小时**检查上游 + `workflow_dispatch` 手动触发，取上游版本 → 交叉编译 → 打 apk → 发布 Release（tag 与上游同名）。

**不需要 OpenWrt SDK**。apk 包格式 = tar.gz + `.PKGINFO`（LuCI 包为 control + data 双段），手工构造即合法包（`apk add` 直接认，与 Alpine abuild、OpenWrt 构建系统产物同构）。SDK 唯一不可替代的场景是**为 OpenWrt 交叉编译原生代码**（musl libc / 内核头 / 工具链）；本项目的 bridge 是纯 Go 静态二进制（任意 Linux 上 `CGO_ENABLED=0 go build` 即得），LuCI 是纯 Lua 文件，都属"预编译文件 + 元数据"形态。

> 注：apk-tools v2 没有 `apk build` 子命令（那是 apk-tools v1 / Alpine abuild 的概念）；apk-tools v2 负责索引/安装/校验，打包这步用 tar + `.PKGINFO`，或在 Alpine 上直接用 abuild。

宿主机手动构建（如需）：

```sh
VER=26.3   # 取自上游 tag
for a in arm64 amd64 arm mips; do
  CGO_ENABLED=0 GOOS=linux GOARCH=$a go build -ldflags "-X main.version=$VER" -o bin/gullix-bridge-$a ./bridge
done
# 2) 打包：参考 .github/workflows/build.yml 的 craft_bridge/craft_luci 逻辑
```

或推送本仓库到 GitHub 后由 Actions 自动完成（见 `.github/workflows/build.yml`）。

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
