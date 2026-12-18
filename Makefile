ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ExplodeLockAnimation
ExplodeLockAnimation_FILES = ELAExplodeAnimation.m
ExplodeLockAnimation_CFLAGS = -fobjc-arc
ExplodeLockAnimation_FRAMEWORKS = UIKit QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk