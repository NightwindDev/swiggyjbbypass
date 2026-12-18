export TARGET := iphone:clang:16.5:14.0
export ARCHS = arm64
export DEBUG = 0
export THEOS ?= /opt/theos

INSTALL_TARGET_PROCESSES = Swiggy

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SwiggyJBBypass

SwiggyJBBypass_FILES = Tweak.x
SwiggyJBBypass_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk
