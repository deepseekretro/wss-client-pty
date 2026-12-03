#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

// Minimal Node-API (N-API v3+) ABI declarations for zero-header cross-compilation.
typedef struct napi_env__* napi_env;
typedef struct napi_value__* napi_value;
typedef struct napi_callback_info__* napi_callback_info;
typedef int napi_status;
typedef napi_value (*napi_callback)(napi_env env, napi_callback_info info);

extern napi_status napi_get_cb_info(
    napi_env env, napi_callback_info cbinfo, size_t* argc,
    napi_value* argv, napi_value* this_arg, void** data) __attribute__((weak));
extern napi_status napi_get_value_string_utf8(
    napi_env env, napi_value value, char* buf, size_t bufsize, size_t* result) __attribute__((weak));
extern napi_status napi_create_int32(
    napi_env env, int32_t value, napi_value* result) __attribute__((weak));
extern napi_status napi_create_function(
    napi_env env, const char* utf8name, size_t length,
    napi_callback cb, void* data, napi_value* result) __attribute__((weak));
extern napi_status napi_set_named_property(
    napi_env env, napi_value object, const char* utf8name, napi_value value) __attribute__((weak));

extern int RBStart(char* cfgJSON);
extern void RBStop(void);

static napi_value napi_rb_start(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {NULL};
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);

    int rc = -1;
    if (argc >= 1 && argv[0] != NULL) {
        size_t len = 0;
        if (napi_get_value_string_utf8(env, argv[0], NULL, 0, &len) == 0) {
            char* buf = (char*)malloc(len + 1);
            if (buf) {
                napi_get_value_string_utf8(env, argv[0], buf, len + 1, &len);
                buf[len] = '\0';
                rc = RBStart(buf);
                free(buf);
            }
        }
    } else {
        rc = RBStart(NULL);
    }

    napi_value res = NULL;
    napi_create_int32(env, rc, &res);
    return res;
}

static napi_value napi_rb_stop(napi_env env, napi_callback_info info) {
    (void)info;
    RBStop();
    napi_value res = NULL;
    napi_create_int32(env, 0, &res);
    return res;
}

__attribute__((visibility("default")))
napi_value napi_register_module_v1(napi_env env, napi_value exports) {
    napi_value fn_start = NULL, fn_stop = NULL;
    if (napi_create_function(env, "start", (size_t)-1, napi_rb_start, NULL, &fn_start) == 0) {
        napi_set_named_property(env, exports, "start", fn_start);
    }
    if (napi_create_function(env, "stop", (size_t)-1, napi_rb_stop, NULL, &fn_stop) == 0) {
        napi_set_named_property(env, exports, "stop", fn_stop);
    }
    return exports;
}
