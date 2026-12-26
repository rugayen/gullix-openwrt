include $(TOPDIR)/rules.mk
include $(INCLUDE_DIR)/host-build.mk
include $(INCLUDE_DIR)/package.mk

PKG_NAME:=gullix-core
PKG_VERSION:=26.4
PKG_RELEASE:=1

PKG_MAINTAINER:=Gullix OpenWrt <dev@example.com>
PKG_LICENSE:=AGPL-3.0
PKG_LICENSE_FILES:=LICENSE

# 源码来自 Gullix 仓库（核心在 gullix-source/Gullix-core-main）
PKG_SOURCE_PROTO:=git
PKG_SOURCE_URL:=https://github.com/Gullix-Development-Team/Gullix.git
PKG_SOURCE_VERSION:=$(call git_version,gullix-core)
PKG_SOURCE_SUBDIR:=gullix-src
PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION).tar.gz

include $(INCLUDE_DIR)/package/golang.mk

GOLANG_PKG:=gullix-core

define Package/gullix-core
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Gullix P2P network core
  URL:=https://github.com/Gullix-Development-Team/Gullix
  DEPENDS:=+golang +PROFILES
endef

define Package/gullix-core/description
  Gullix P2P network core (device identity, QUIC links, lighthouse discovery,
  TCP/UDP service sharing) plus an HTTP-to-gRPC bridge for LuCI control.
endef

define Build/Configure
endef

# 交叉编译核心与 bridge（纯静态）
define Build/Compile
  $(call Go/Compile/golang, \
    ./gullix-source/Gullix-core-main, \
    ./bridge)
endef

define Package/gullix-core/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_BIN) $(PKG_INSTALL_DIR)/gullix-core $(1)/usr/bin/gullix-core
	$(INSTALL_BIN) $(PKG_INSTALL_DIR)/gullix-bridge $(1)/usr/bin/gullix-bridge
	$(INSTALL_BIN) ./files/etc/init.d/gullix $(1)/etc/init.d/gullix
	$(INSTALL_CONF) ./files/etc/config/gullix $(1)/etc/config/gullix
endef

define Package/gullix-core/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
/etc/init.d/gullix enable >/dev/null 2>&1 || true
exit 0
endef

$(eval $(call BuildPackage,gullix-core))
