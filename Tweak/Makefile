TARGET := iphone:clang:latest:15.0
ARCHS = arm64
DEBUG = 0
FINALPACKAGE = 1
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YTClean
YTClean_FILES = Tweak.x
YTClean_FRAMEWORKS = UIKit Foundation
YTClean_CFLAGS = -fobjc-arc -I$(THEOS_PROJECT_DIR) -Wno-deprecated-declarations -Wno-unguarded-availability-new

include $(THEOS_MAKE_PATH)/tweak.mk
