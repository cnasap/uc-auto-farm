# Theos / TrollStore 插件编译配置（iOS 14.4+，arm64）
TARGET := iphone:clang:latest:14.4
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Taobao

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TBWoolGuard
TBWoolGuard_FILES = TBWoolGuard.m
TBWoolGuard_FRAMEWORKS = UIKit WebKit

include $(THEOS_MAKE_PATH)/tweak.mk
