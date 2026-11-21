/* A complete native tool plugin, written from docs/plugins.md and sdk/plugin/ymir_plugin.h only.
 * It registers one tool, `greet`, which answers {"text":"hello, NAME"}. */
#include <string.h>

#include "ymir_plugin.h"

static const char REGISTRATION[] =
    "[{\"kind\":\"tool\",\"id\":\"greet\",\"description\":\"Greets a name.\","
    "\"input_schema\":\"{\\\"type\\\":\\\"object\\\",\\\"properties\\\":{\\\"name\\\":{\\\"type\\\":\\\"string\\\"}}}\"}]";

static int same(ymir_plugin_string s, const char *text) {
  size_t n = strlen(text);
  return s.len == n && memcmp(s.data, text, n) == 0;
}

static void emit_text(ymir_plugin_emit emit, void *emit_ctx, int32_t is_error, const char *text, size_t len) {
  ymir_plugin_string value = {(const uint8_t *)text, (uint64_t)len};
  emit(emit_ctx, is_error, value);
}

static int32_t hello_create(ymir_plugin_string config, void **plugin_ctx) {
  (void)config;
  *plugin_ctx = NULL;
  return 0;
}

/* tool.greet gets the final arguments, e.g. {"name":"Ada"}. A real plugin parses JSON; this
 * one copies the first string value it finds, at most 64 bytes, without escapes. */
static int32_t greet(ymir_plugin_string input, ymir_plugin_emit emit, void *emit_ctx) {
  char out[128];
  const char *name = "world";
  size_t name_len = 5;
  const char *key = "\"name\":\"";
  size_t key_len = strlen(key);
  for (uint64_t i = 0; i + key_len <= input.len; i++) {
    if (memcmp(input.data + i, key, key_len) != 0) continue;
    const char *start = (const char *)input.data + i + key_len;
    size_t len = 0;
    while (i + key_len + len < input.len && start[len] != '"' && start[len] != '\\' && len < 64) len++;
    name = start;
    name_len = len;
    break;
  }
  size_t used = 0;
  memcpy(out, "{\"text\":\"hello, ", 16);
  used = 16;
  memcpy(out + used, name, name_len);
  used += name_len;
  memcpy(out + used, "\"}", 2);
  used += 2;
  emit_text(emit, emit_ctx, 0, out, used);
  return 0;
}

static int32_t hello_invoke(void *plugin_ctx, ymir_plugin_string operation, ymir_plugin_string input,
                            ymir_plugin_string config, ymir_plugin_emit emit, void *emit_ctx) {
  (void)plugin_ctx;
  (void)config;
  if (same(operation, "register")) {
    emit_text(emit, emit_ctx, 0, REGISTRATION, sizeof(REGISTRATION) - 1);
    return 0;
  }
  if (same(operation, "tool.greet")) return greet(input, emit, emit_ctx);
  const char *why = "hello: unsupported operation";
  emit_text(emit, emit_ctx, 1, why, strlen(why));
  return 1;
}

static void hello_destroy(void *plugin_ctx) { (void)plugin_ctx; }

static const ymir_plugin_api API = {
    sizeof(ymir_plugin_api), YMIR_PLUGIN_ABI_MAJOR, YMIR_PLUGIN_ABI_MINOR, YMIR_PLUGIN_CONTRACT_MAJOR,
    hello_create,            hello_invoke,          hello_destroy,
};

YMIR_PLUGIN_EXPORT const ymir_plugin_api *ymir_plugin_entry(uint32_t abi_major, uint32_t max_minor) {
  (void)max_minor;
  return abi_major == YMIR_PLUGIN_ABI_MAJOR ? &API : NULL;
}
