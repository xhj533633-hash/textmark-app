THEOS_DEVICE_IP = localhost
ARCHS = arm64
TARGET = iphone:clang:16.5:15.0

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = TextMark

TextMark_FILES = main.m AppDelegate.m RootViewController.m
TextMark_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore Vision Photos PhotosUI CoreImage
TextMark_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/application.mk
