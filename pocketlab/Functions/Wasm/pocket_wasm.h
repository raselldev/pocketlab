//  pocket_wasm.h
//  Runs a WASI "command" module once (CGI style) on top of wasm3.
//  stdin/stdout/stderr are in-memory buffers; there is no filesystem access.

#ifndef POCKET_WASM_H
#define POCKET_WASM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Host callback for the `pocket.fetch` import. `request` is a JSON document.
/// On success return 0 and set `*response` to a malloc'd JSON document (freed by the runtime).
typedef int32_t (*pocket_fetch_callback)(void *userdata,
                                         const uint8_t *request, size_t request_len,
                                         uint8_t **response, size_t *response_len);

typedef struct PocketWasmOptions {
    const char *const *argv;
    uint32_t argc;
    /// "KEY=VALUE" strings.
    const char *const *envp;
    uint32_t envc;
    const uint8_t *stdin_data;
    size_t stdin_len;
    /// Instruction budget (wasm3 gas units). 0 = unlimited.
    uint64_t gas_limit;
    /// Max linear memory in bytes. 0 = wasm3 default.
    uint64_t memory_limit;
    /// Max bytes captured per output stream; extra output is dropped.
    size_t max_output;
    pocket_fetch_callback fetch;
    void *fetch_userdata;
} PocketWasmOptions;

typedef enum PocketWasmStatus {
    POCKET_WASM_OK = 0,
    POCKET_WASM_LOAD_ERROR = 1,
    POCKET_WASM_TRAP = 2,
    POCKET_WASM_OUT_OF_GAS = 3,
    POCKET_WASM_NO_ENTRY = 4,
} PocketWasmStatus;

typedef struct PocketWasmResult {
    PocketWasmStatus status;
    int32_t exit_code;
    char error[512];
    uint8_t *stdout_data;
    size_t stdout_len;
    uint8_t *stderr_data;
    size_t stderr_len;
    uint64_t gas_used;
} PocketWasmResult;

/// Instantiates `wasm` in a fresh runtime, calls `_start`, and tears everything down.
/// Must run on a thread with a large stack (≥ 8 MB).
void pocket_wasm_run(const uint8_t *wasm, size_t wasm_len, const PocketWasmOptions *options, PocketWasmResult *result);

/// Frees buffers inside `result`.
void pocket_wasm_result_free(PocketWasmResult *result);

#ifdef __cplusplus
}
#endif

#endif
