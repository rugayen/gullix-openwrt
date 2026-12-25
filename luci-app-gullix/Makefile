include $(TOPDIR)/rules.mk
include $(INCLUDE_DIR)/package.mk

PKG_NAME:=luci-app-gullix
PKG_VERSION:=26.3
PKG_RELEASE:=1

define Package/luci-app-gullix
  SECTION:=luci
  CATEGORY:=LuCI
  TITLE:=LuCI support for Gullix P2P network core
  URL:=https://github.com/Gullix-Development-Team/Gullix
  DEPENDS:=+gullix-core
endef

define Package/luci-app-gullix/description
  LuCI web interface for the Gullix network core:
  dashboard, device trust management and service sharing.
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/luci-app-gullix/install
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/controller
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/model/cbi/gullix
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/view/gullix
	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_DATA) ./luasrc/controller/gullix.lua $(1)/usr/lib/lua/luci/controller/
	$(INSTALL_DATA) ./luasrc/model/cbi/gullix/settings.lua $(1)/usr/lib/lua/luci/model/cbi/gullix/
	$(INSTALL_DATA) ./luasrc/view/gullix/status.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_DATA) ./luasrc/view/gullix/devices.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_DATA) ./luasrc/view/gullix/services.htm $(1)/usr/lib/lua/luci/view/gullix/
	$(INSTALL_DATA) ./root/usr/share/luci/menu.d/gullix.json $(1)/usr/share/luci/menu.d/
endef

$(eval $(call BuildPackage,luci-app-gullix))
