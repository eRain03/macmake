TARGET := iphone:clang:latest:14.0
ARCHS  := arm64

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME := IPBar

IPBar_FILES      := IPBar.m AuthBypass.m
IPBar_FRAMEWORKS := UIKit Foundation CoreGraphics QuartzCore
# -Wno-deprecated-declarations：Theos 把 deprecation 当 error，SDK 升级后容易误伤，
# 这里显式关掉；代码里已尽量不用废弃 API。
IPBar_CFLAGS     := -fobjc-arc -Wno-nullability-completeness -Wno-deprecated-declarations
# 注入后 dylib 放在 App 包的 Frameworks/ 下，install_name 必须与注入路径一致
IPBar_LDFLAGS    := -install_name @executable_path/Frameworks/IPBar.dylib

include $(THEOS_MAKE_PATH)/library.mk

# macOS 本地：make dist 直接得到签名好的 dist/IPBar.dylib
.PHONY: dist
dist: all
	@mkdir -p dist
	@cp "$(THEOS_STAGING_DIR)/usr/lib/IPBar.dylib" dist/IPBar.dylib 2>/dev/null || \
	 cp "$$(find .theos/obj -name IPBar.dylib | head -n1)" dist/IPBar.dylib
	@$(THEOS)/bin/ldid -S dist/IPBar.dylib || true
	@file dist/IPBar.dylib
