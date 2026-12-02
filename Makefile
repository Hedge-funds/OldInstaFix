ARCHS = armv7
TARGET = iphone:clang:9.3:9.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = OldInstaFix OIFLaunchFullscreen
OldInstaFix_FILES = OldInstaFix.m WebFeedParser.m WebFeedTransport.m WebFeedPreview.m OIFReelsNative.m OIFReelsOverlay.m OIFFullscreenLayout.m
OldInstaFix_CFLAGS = -fobjc-arc
OldInstaFix_FRAMEWORKS = Foundation UIKit Security CoreGraphics ImageIO CoreImage AudioToolbox
OldInstaFix_LIBRARIES = substrate z sqlite3

OIFLaunchFullscreen_FILES = OIFLaunchFullscreen.m
OIFLaunchFullscreen_CFLAGS = -fobjc-arc
OIFLaunchFullscreen_FRAMEWORKS = Foundation UIKit

include $(THEOS_MAKE_PATH)/tweak.mk
