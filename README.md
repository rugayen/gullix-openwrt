# Gullix OpenWrt 客户端（OpenWrt 25.12 + LuCI，apk 包）

参考 [Gullix-Development-Team/Gullix](https://github.com/Gullix-Development-Team/Gullix)（Go 网络核心 + 本机 TLS gRPC 控制接口，默认 `127.0.0.1:9000`）为 OpenWrt 25.12 打造的路由器端客户端。

## 组成

```
gullix-openwrt/
├── Makefile                  # apk 包：gullix-core（核心 + bridge + init.d + UCI）
├── files/                    # 安装到路由器的文件
│   ├── etc/init.d/gullix    # procd 服务脚本
│   ├── etc/config/gullix     # UCI 配置
│   └── usr/bin/gullix-bridge # （构建产物）
├── luci-app-gullix/          # LuCI 应用包（独立 apk）
│   ├── luasrc/controller/gullix.lua       # 菜单 + JSON API 端点
│   ├── luasrc/view/gullix/                # 页面（仪表盘/设备/服务/设置）
│   ├── luasrc/model/cbi/gullix/settings.lua
│   └── root/usr/share/luci/menu.d/gullix.json
├── bridge/                   # HTTP→gRPC bridge（Go），LuCI 经它访问核心
├── scripts/build.sh          # 构建 apk 一键脚本
└── .github/workflows/build.yml  # GitHub Actions 多架构构建
```

架构：LuCI（Lua）→ HTTP/JSON（`127.0.0.1:8787`）→ bridge（Go）→ gRPC（`127.0.0.1:9000`）→ Gullix 核心。

## 包形态说明

- OpenWrt 25.12 包管理器为 **apk-tools**：包文件为 `.apk`，安装命令 `apk add`。
- 本项目为**纯原生 apk 包**：核心 + bridge 直接跑在路由器上（procd 托管），**不使用 Docker**。
- OpenWrt 25.12 构建系统产出的包即 `.apk`，Makefile 格式与旧版一致，仅产物后缀不同。

## 部署（路由器上）

```sh
apk add gullix-core_26.3-1_<arch>.apk
apk add luci-app-gullix_26.3-1_<arch>.apk
uci set gullix.@gullix[0].enabled='1'
uci set gullix.@gullix[0].portal_url='https://2t2t.top'
uci commit gullix
/etc/init.d/gullix enable
/etc/init.d/gullix start
```

> 离线安装：把两个 `.apk` scp 到路由器再 `apk add ./xxx.apk`；联网仓库则配好 `/etc/apk/repositories` 后 `apk add gullix-core luci-app-gullix`。

LuCI 入口：**服务 → Gullix**（仪表盘 / 设备信任 / 服务共享 / 设置）。LuCI 2（OpenWrt 25.12 默认）经 `luci-compat` 运行本 Lua 应用；如需原生 LuCI 2，把 `luasrc` 迁入 `applications/luci-app-gullix/htdocs` 体系即可，API 不变。

## 构建

**不需要 OpenWrt SDK**——apk-tools 本身就是打包器（`apk build`，与 Alpine abuild 同一底层）。SDK 只在需要为 OpenWrt **交叉编译原生代码**（musl libc / 内核头 / 工具链）时才必须；本项目的 bridge 是纯 Go 静态二进制（任意 Linux 上 `CGO_ENABLED=0 go build` 即得），LuCI 是纯 Lua 文件，两者都属"预编译文件 + 元数据"形态。

宿主机需 Go ≥ 1.22（交叉编译用）：

```sh
# 1) 交叉编译 bridge（4 架构）
for a in arm64 amd64 arm mips; do
  CGO_ENABLED=0 GOOS=linux GOARCH=$a go build -ldflags "-X main.version=26.3" -o bin/gullix-bridge-$a ./bridge
done

# 2) apk-tools 打包（任意 Linux；路由器本机也行，apk-tools 自带）
curl -LO https://dl-cdn.alpinelinux.org/alpine/v3.21/main/x86_64/apk-tools-static-2.14.15-r0.apk
tar xzf apk-tools-static-2.14.15-r0.apk   # 得到 sbin/apk.static
# 按上面的 craft_bridge/craft_luci 逻辑准备 stage 目录（含 .PKGINFO），然后：
./sbin/apk.static build stage/gullix-bridge-arm64   # 产出 gullix-bridge-26.3-1.apk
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
