#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "tinyasr.h"

static void set_err_out(JNIEnv *env, jobjectArray errOut, const char *err) {
    if (errOut == NULL || err == NULL) return;
    if ((*env)->GetArrayLength(env, errOut) <= 0) return;
    jstring jerr = (*env)->NewStringUTF(env, err);
    if (jerr != NULL) {
        (*env)->SetObjectArrayElement(env, errOut, 0, jerr);
        (*env)->DeleteLocalRef(env, jerr);
    }
}

JNIEXPORT jint JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeVersion(
    JNIEnv *env, jobject thiz
) {
    (void)env;
    (void)thiz;
    return (jint)tinyasr_version();
}

JNIEXPORT jlong JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeLoadFile(
    JNIEnv *env, jobject thiz, jstring jAsrPath, jstring jVadPath, jobjectArray errOut
) {
    (void)thiz;
    if (jAsrPath == NULL || jVadPath == NULL) {
        set_err_out(env, errOut, "model path is null");
        return 0;
    }
    const char *asrPath = (*env)->GetStringUTFChars(env, jAsrPath, NULL);
    const char *vadPath = (*env)->GetStringUTFChars(env, jVadPath, NULL);
    char err[512];
    err[0] = '\0';
    tinyasr_models *m = tinyasr_load_file(asrPath, vadPath, err, sizeof(err));
    (*env)->ReleaseStringUTFChars(env, jAsrPath, asrPath);
    (*env)->ReleaseStringUTFChars(env, jVadPath, vadPath);
    if (m == NULL) {
        set_err_out(env, errOut, err[0] ? err : "tinyasr_load_file failed");
        return 0;
    }
    return (jlong)(uintptr_t)m;
}

JNIEXPORT jboolean JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeSetParaFile(
    JNIEnv *env, jobject thiz, jlong handle, jstring jParaPath, jobjectArray errOut
) {
    (void)thiz;
    tinyasr_models *m = (tinyasr_models *)(uintptr_t)handle;
    if (m == NULL || jParaPath == NULL) return JNI_FALSE;
    const char *paraPath = (*env)->GetStringUTFChars(env, jParaPath, NULL);
    char err[512];
    err[0] = '\0';
    int ok = tinyasr_set_para_file(m, paraPath, err, sizeof(err));
    (*env)->ReleaseStringUTFChars(env, jParaPath, paraPath);
    if (!ok) {
        set_err_out(env, errOut, err[0] ? err : "tinyasr_set_para_file failed");
        return JNI_FALSE;
    }
    return JNI_TRUE;
}

JNIEXPORT void JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeSetThreads(
    JNIEnv *env, jobject thiz, jlong handle, jint threads
) {
    (void)env;
    (void)thiz;
    tinyasr_models *m = (tinyasr_models *)(uintptr_t)handle;
    if (m != NULL && threads > 0) {
        tinyasr_set_threads(m, (uint32_t)threads);
    }
}

JNIEXPORT void JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeFreeModel(
    JNIEnv *env, jobject thiz, jlong handle
) {
    (void)env;
    (void)thiz;
    tinyasr_models *m = (tinyasr_models *)(uintptr_t)handle;
    if (m != NULL) {
        tinyasr_free(m);
    }
}

JNIEXPORT jlong JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeFileNew(
    JNIEnv *env, jobject thiz, jlong modelHandle, jstring jLang, jint beam, jobjectArray errOut
) {
    (void)thiz;
    tinyasr_models *m = (tinyasr_models *)(uintptr_t)modelHandle;
    if (m == NULL || jLang == NULL) {
        set_err_out(env, errOut, "model handle or lang is null");
        return 0;
    }
    const char *lang = (*env)->GetStringUTFChars(env, jLang, NULL);
    char err[512];
    err[0] = '\0';
    tinyasr_file *f = tinyasr_file_new(m, lang, beam > 0 ? (uint32_t)beam : 0U, err, sizeof(err));
    (*env)->ReleaseStringUTFChars(env, jLang, lang);
    if (f == NULL) {
        set_err_out(env, errOut, err[0] ? err : "tinyasr_file_new failed");
        return 0;
    }
    return (jlong)(uintptr_t)f;
}

JNIEXPORT void JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeFilePushPcm16(
    JNIEnv *env, jobject thiz, jlong fileHandle, jbyteArray jPcm16, jint offset, jint length
) {
    (void)thiz;
    tinyasr_file *f = (tinyasr_file *)(uintptr_t)fileHandle;
    if (f == NULL || jPcm16 == NULL || offset < 0 || length < 2) return;
    jsize arrLen = (*env)->GetArrayLength(env, jPcm16);
    if (offset >= arrLen) return;
    jsize maxBytes = arrLen - offset;
    if (length > maxBytes) length = maxBytes;
    size_t totalSamples = (size_t)(length / 2);
    if (totalSamples == 0) return;

    jbyte *raw = (*env)->GetByteArrayElements(env, jPcm16, NULL);
    if (raw == NULL) return;
    const uint8_t *src = (const uint8_t *)(raw + offset);

    float buf[4096];
    size_t pos = 0;
    while (pos < totalSamples) {
        size_t chunk = totalSamples - pos;
        if (chunk > 4096) chunk = 4096;
        for (size_t i = 0; i < chunk; i++) {
            size_t b = (pos + i) * 2;
            int16_t s = (int16_t)((uint16_t)src[b] | ((uint16_t)src[b + 1] << 8));
            buf[i] = (float)s * (1.0f / 32768.0f);
        }
        tinyasr_file_push(f, buf, chunk);
        pos += chunk;
    }

    (*env)->ReleaseByteArrayElements(env, jPcm16, raw, JNI_ABORT);
}

JNIEXPORT void JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeFileFinish(
    JNIEnv *env, jobject thiz, jlong fileHandle
) {
    (void)env;
    (void)thiz;
    tinyasr_file *f = (tinyasr_file *)(uintptr_t)fileHandle;
    if (f != NULL) {
        tinyasr_file_finish(f);
    }
}

JNIEXPORT jbyteArray JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeFileNextBytes(
    JNIEnv *env, jobject thiz, jlong fileHandle
) {
    (void)thiz;
    tinyasr_file *f = (tinyasr_file *)(uintptr_t)fileHandle;
    if (f == NULL) return NULL;
    const char *json = tinyasr_file_next(f);
    if (json == NULL) return NULL;
    size_t len = strlen(json);
    jbyteArray out = (*env)->NewByteArray(env, (jsize)len);
    if (out == NULL) return NULL;
    if (len > 0) {
        (*env)->SetByteArrayRegion(env, out, 0, (jsize)len, (const jbyte *)json);
    }
    return out;
}

JNIEXPORT jfloat JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeFileProgress(
    JNIEnv *env, jobject thiz, jlong fileHandle
) {
    (void)env;
    (void)thiz;
    tinyasr_file *f = (tinyasr_file *)(uintptr_t)fileHandle;
    if (f == NULL) return -1.0f;
    return (jfloat)tinyasr_file_progress(f);
}

JNIEXPORT void JNICALL
Java_com_oquno_respeaker_1clip_1transcriber_localtranscriber_TinyAsrNative_nativeFileFree(
    JNIEnv *env, jobject thiz, jlong fileHandle
) {
    (void)env;
    (void)thiz;
    tinyasr_file *f = (tinyasr_file *)(uintptr_t)fileHandle;
    if (f != NULL) {
        tinyasr_file_free(f);
    }
}
