#include <stdint.h>
#include <stdlib.h>

// Minimal JNI ABI definitions (avoids requiring jni.h for cross-compilation).
// GetStringUTFChars is slot 169, ReleaseStringUTFChars is slot 170 in JNINativeInterface_.
typedef const struct JNINativeInterface_ *JNIEnv;
typedef void *jobject;
typedef jobject jclass;
typedef jobject jstring;
typedef unsigned char jboolean;
typedef int32_t jint;

struct JNINativeInterface_ {
    void *reserved[169];
    const char *(*GetStringUTFChars)(JNIEnv *env, jstring str, jboolean *isCopy);
    void (*ReleaseStringUTFChars)(JNIEnv *env, jstring str, const char *chars);
};

extern int RBStart(char *cfgJSON);
extern void RBStop(void);

__attribute__((visibility("default")))
jint Java_com_workbench_RbAgent_start(JNIEnv *env, jclass cls, jstring cfgJson) {
    (void)cls;
    if (!env || !*env) return -1;
    if (!cfgJson) return (jint)RBStart(NULL);
    const char *utf = (**env).GetStringUTFChars(env, cfgJson, NULL);
    if (!utf) return -1;
    int rc = RBStart((char *)utf);
    (**env).ReleaseStringUTFChars(env, cfgJson, utf);
    return (jint)rc;
}

__attribute__((visibility("default")))
void Java_com_workbench_RbAgent_stop(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    RBStop();
}
