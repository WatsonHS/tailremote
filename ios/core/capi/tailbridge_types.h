#ifndef TAILBRIDGE_TYPES_H
#define TAILBRIDGE_TYPES_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*tb_json_cb)(void *ctx, const char *json_utf8);
typedef void (*tb_string_cb)(void *ctx, const char *str_utf8);

typedef struct tb_callbacks {
    void *ctx;
    tb_json_cb on_node_status;
    tb_string_cb on_auth_url;
    tb_json_cb on_control_event;
    tb_string_cb on_log;
} tb_callbacks_t;

#ifdef __cplusplus
}
#endif

#endif /* TAILBRIDGE_TYPES_H */
