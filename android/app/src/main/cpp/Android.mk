# Native tun2socks engine and JNI adapter.
HEV_LOCAL_PATH := $(call my-dir)

include $(HEV_LOCAL_PATH)/hev-socks5-tunnel-src/Android.mk

LOCAL_PATH := $(HEV_LOCAL_PATH)
include $(CLEAR_VARS)
LOCAL_MODULE := hev-tunnel-jni
LOCAL_SRC_FILES := hev-tunnel-jni.c
LOCAL_C_INCLUDES := $(HEV_LOCAL_PATH)/hev-socks5-tunnel-src/src $(HEV_LOCAL_PATH)/hev-socks5-tunnel-src/src/core/include
LOCAL_SHARED_LIBRARIES := hev-socks5-tunnel
LOCAL_LDLIBS := -llog
LOCAL_LDFLAGS += -Wl,-z,max-page-size=16384
LOCAL_LDFLAGS += -Wl,-z,common-page-size=16384
include $(BUILD_SHARED_LIBRARY)
