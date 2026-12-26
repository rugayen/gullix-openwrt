include $(TOPDIR)/rules.mk
include $(INCLUDE_DIR)/package.mk

PKG_NAME:=luci-app-gullix
PKG_VERSION:=26.4
PKG_RELEASE:=1

GULLIX_FILES:=$(CURDIR)/../files

define Package/luci-app-gullix
  SECTION:=luci
  CATEGORY:=LuCI
  TITLE:=LuCI support for Gullix P2P network core
  URL:=https://github.com/Gullix-Development-Team/Gullix
  DEPENDS:=+gullix-core +luci-base +luci-lua-runtime +luci-compat
endef

define Package/luci-app-gullix/description
  LuCI web interface for the Gullix network core:
  dashboard (start/stop/restart + auto-start switch), trusted devices,
  published services and settings.
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/luci-app-gullix/install
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/controller
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/view/gullix
	$(INSTALL_DIR) $(1)/usr/share/gullix
	$(INSTALL_DATA) ./luasrc/controller/gullix.lua $(1)/usr/lib/lua/luci/controller/
	$(INSTALL_DATA) ./luasrc/view/gullix/status.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_DATA) ./luasrc/view/gullix/devices.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_DATA) ./luasrc/view/gullix/services.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_DATA) ./luasrc/view/gullix/settings.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_DATA) ./luasrc/view/gullix/style.inc.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_DATA) ./luasrc/view/gullix/nav.inc.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_BIN) $(GULLIX_FILES)/usr/share/gullix/firewall.sh $(1)/usr/share/gullix/
	$(INSTALL_BIN) $(GULLIX_FILES)/usr/share/gullix/post-install $(1)/usr/share/gullix/
	$(INSTALL_BIN) $(GULLIX_FILES)/usr/share/gullix/pre-deinstall $(1)/usr/share/gullix/
endef

define Package/luci-app-gullix/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
/usr/share/gullix/firewall.sh add >/dev/null 2>&1 || true
exit 0
endef

define Package/luci-app-gullix/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
/usr/share/gullix/firewall.sh remove >/dev/null 2>&1 || true
exit 0
endef

$(eval $(call BuildPackage,luci-app-gullix))
