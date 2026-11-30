#include <jni.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <android/log.h>

#include "hev-main.h"

#define LOG_TAG "HevTun2Socks"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)

static pthread_mutex_t state_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_t tunnel_thread;
static int thread_created = 0;
static atomic_int tunnel_running;
static char *config_content = NULL;
static int tun_fd_global = -1;

static void *tunnel_thread_main(void *unused) {
    (void) unused;
    LOGI("tun2socks worker started");
    int result = hev_socks5_tunnel_main_from_str(
        (const unsigned char *) config_content,
        (unsigned int) strlen(config_content),
        tun_fd_global
    );
    LOGI("tun2socks worker exited with result=%d", result);
    atomic_store_explicit(&tunnel_running, 0, memory_order_release);
    return NULL;
}

JNIEXPORT jint JNICALL
Java_com_dnstt_vpn_HevTun2Socks_nativeStart(
    JNIEnv *env, jobject thiz, jstring config, jint tun_fd
) {
    (void) thiz;
    pthread_mutex_lock(&state_mutex);

    if (thread_created) {
        LOGW("Previous tun2socks worker still has a thread handle; stopping it first");
        if (atomic_load_explicit(&tunnel_running, memory_order_acquire)) {
            hev_socks5_tunnel_quit();
        }
        pthread_t old_thread = tunnel_thread;
        pthread_mutex_unlock(&state_mutex);
        pthread_join(old_thread, NULL);
        pthread_mutex_lock(&state_mutex);
        thread_created = 0;
        atomic_store_explicit(&tunnel_running, 0, memory_order_release);
        free(config_content);
        config_content = NULL;
    }

    const char *utf = (*env)->GetStringUTFChars(env, config, NULL);
    if (utf == NULL) {
        pthread_mutex_unlock(&state_mutex);
        LOGE("Could not read native config string");
        return -1;
    }

    config_content = strdup(utf);
    (*env)->ReleaseStringUTFChars(env, config, utf);
    if (config_content == NULL) {
        pthread_mutex_unlock(&state_mutex);
        LOGE("Could not allocate native config");
        return -1;
    }

    tun_fd_global = tun_fd;
    atomic_store_explicit(&tunnel_running, 1, memory_order_release);
    int result = pthread_create(&tunnel_thread, NULL, tunnel_thread_main, NULL);
    if (result != 0) {
        tunnel_running = 0;
        tun_fd_global = -1;
        free(config_content);
        config_content = NULL;
        pthread_mutex_unlock(&state_mutex);
        LOGE("pthread_create failed: %d", result);
        return -1;
    }

    thread_created = 1;
    pthread_mutex_unlock(&state_mutex);
    LOGI("tun2socks worker launched for TUN fd=%d", tun_fd);
    return 0;
}

JNIEXPORT void JNICALL
Java_com_dnstt_vpn_HevTun2Socks_nativeStop(
    JNIEnv *env, jobject thiz
) {
    (void) env;
    (void) thiz;
    pthread_mutex_lock(&state_mutex);
    if (!thread_created) {
        pthread_mutex_unlock(&state_mutex);
        return;
    }

    pthread_t old_thread = tunnel_thread;
    if (atomic_load_explicit(&tunnel_running, memory_order_acquire)) {
        hev_socks5_tunnel_quit();
    }
    pthread_mutex_unlock(&state_mutex);

    pthread_join(old_thread, NULL);

    pthread_mutex_lock(&state_mutex);
    thread_created = 0;
    tunnel_running = 0;
    tun_fd_global = -1;
    free(config_content);
    config_content = NULL;
    pthread_mutex_unlock(&state_mutex);
    LOGI("tun2socks worker stopped");
}

JNIEXPORT jboolean JNICALL
Java_com_dnstt_vpn_HevTun2Socks_nativeIsRunning(
    JNIEnv *env, jobject thiz
) {
    (void) env;
    (void) thiz;
    return atomic_load_explicit(&tunnel_running, memory_order_acquire) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jlongArray JNICALL
Java_com_dnstt_vpn_HevTun2Socks_nativeGetStats(
    JNIEnv *env, jobject thiz
) {
    (void) thiz;
    size_t tx_packets = 0, tx_bytes = 0, rx_packets = 0, rx_bytes = 0;
    if (atomic_load_explicit(&tunnel_running, memory_order_acquire)) {
        hev_socks5_tunnel_stats(&tx_packets, &tx_bytes, &rx_packets, &rx_bytes);
    }

    jlong values[4] = {
        (jlong) tx_packets, (jlong) tx_bytes,
        (jlong) rx_packets, (jlong) rx_bytes
    };
    jlongArray result = (*env)->NewLongArray(env, 4);
    if (result != NULL) {
        (*env)->SetLongArrayRegion(env, result, 0, 4, values);
    }
    return result;
}
