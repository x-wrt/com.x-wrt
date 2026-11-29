include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for one-click VPN
LUCI_DEPENDS:=+luci-compat
LUCI_DEFAULT:=PACKAGE_luci-compat && PACKAGE_pptpd

PKG_LICENSE:=GPL-2.0

define Package/luci-app-oneclick-vpn/conffiles
/etc/config/oneclick_vpn
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
