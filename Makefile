ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless

SUBPROJECTS += KeyCatPrefs

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = KeyCat
KeyCat_FILES = Tweak.xm
KeyCat_CFLAGS = -fobjc-arc
KeyCat_FRAMEWORKS = UIKit Foundation QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
