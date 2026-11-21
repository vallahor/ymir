#ifndef YMIR_PLUGIN_H
#define YMIR_PLUGIN_H
/* The ymir native plugin ABI. This header is the contract: docs/plugins.md explains it.
 *
 * - Natural C alignment, no packed structs, the C calling convention.
 * - A string is a borrowed UTF-8 byte span (no NUL needed), valid only until the call that
 *   receives it returns. The receiver copies what it keeps.
 * - The server calls one instance at a time: never two calls at once, never from a callback.
 * - `invoke` calls `emit` exactly once, also on an error, before it returns. The server copies
 *   the bytes at once; the plugin keeps ownership of its storage. Return 0 on success.
 * - No exception, panic or unwind crosses this boundary. No thread or detached callback may use
 *   a pointer of the server after the call returns.
 * - `ymir_plugin_entry` only negotiates the version: no effects. The table it returns lives
 *   until the library is unloaded; the server keeps libraries loaded until it ends.
 * - `create` makes the plugin's private context from the configuration; `destroy` frees it.
 * - Native plugins are trusted in-process code. They are NOT sandboxed.
 */
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

#define YMIR_PLUGIN_ABI_MAJOR 1u
#define YMIR_PLUGIN_ABI_MINOR 0u
#define YMIR_PLUGIN_CONTRACT_MAJOR 1u

typedef struct {
  const uint8_t *data;
  uint64_t len;
} ymir_plugin_string;

typedef void (*ymir_plugin_emit)(void *emit_ctx, int32_t is_error, ymir_plugin_string value);

typedef struct {
  /* sizeof(ymir_plugin_api) of the plugin's build: the server reads only the fields it covers. */
  uint32_t struct_size;
  /* YMIR_PLUGIN_ABI_MAJOR: must match the server's exactly. */
  uint32_t abi_major;
  /* YMIR_PLUGIN_ABI_MINOR: a later minor only appends fields. */
  uint32_t abi_minor;
  /* YMIR_PLUGIN_CONTRACT_MAJOR: the operation contract (docs/plugins.md). */
  uint32_t contract_major;
  int32_t (*create)(ymir_plugin_string config, void **plugin_ctx);
  int32_t (*invoke)(void *plugin_ctx, ymir_plugin_string operation, ymir_plugin_string input,
                    ymir_plugin_string config, ymir_plugin_emit emit, void *emit_ctx);
  void (*destroy)(void *plugin_ctx);
} ymir_plugin_api;

/* Null functions are refused. `register` gets the input {} and emits a JSON array of
 * descriptors. The configuration is the project's JSON object for this plugin. */

#if defined(_WIN32)
#define YMIR_PLUGIN_EXPORT __declspec(dllexport)
#else
#define YMIR_PLUGIN_EXPORT __attribute__((visibility("default")))
#endif

/* Returns the table, or NULL when the plugin does not support `abi_major`. `max_minor` is the
 * highest minor the server reads. */
YMIR_PLUGIN_EXPORT const ymir_plugin_api *ymir_plugin_entry(uint32_t abi_major, uint32_t max_minor);

#ifdef __cplusplus
}
#endif
#endif
