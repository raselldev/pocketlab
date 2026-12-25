//  pocket_wasm.c
//  Minimal WASI preview1 implementation (in-memory stdio, no filesystem) plus the
//  `pocket.fetch` host import, on top of wasm3.

#include "pocket_wasm.h"

#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "../../ThirdParty/wasm3/wasm3.h"

// WASI errno values.
enum {
    WASI_ESUCCESS = 0,
    WASI_EBADF = 8,
    WASI_EFAULT = 21,
    WASI_EINVAL = 28,
    WASI_EIO = 29,
    WASI_ENOSYS = 52,
    WASI_ESPIPE = 70,
    WASI_ENOTCAPABLE = 76,
};

typedef struct Buffer {
    uint8_t *data;
    size_t len;
    size_t cap;
    size_t max;
} Buffer;

typedef struct Context {
    const PocketWasmOptions *options;
    size_t stdin_pos;
    Buffer out;
    Buffer err;
    int32_t exit_code;
    bool exited;
    uint8_t *fetch_response;
    size_t fetch_response_len;
} Context;

static void buffer_append(Buffer *buffer, const uint8_t *bytes, size_t len) {
    if (buffer->len >= buffer->max) return;
    if (len > buffer->max - buffer->len) len = buffer->max - buffer->len;
    if (buffer->len + len > buffer->cap) {
        size_t cap = buffer->cap ? buffer->cap : 4096;
        while (cap < buffer->len + len) cap *= 2;
        uint8_t *grown = realloc(buffer->data, cap);
        if (!grown) return;
        buffer->data = grown;
        buffer->cap = cap;
    }
    memcpy(buffer->data + buffer->len, bytes, len);
    buffer->len += len;
}

static Context *ctx_of(IM3Runtime runtime) {
    return (Context *)m3_GetUserData(runtime);
}

// MARK: - args / environ

static uint32_t strings_size(const char *const *list, uint32_t count) {
    uint32_t total = 0;
    for (uint32_t i = 0; i < count; i++) total += (uint32_t)strlen(list[i]) + 1;
    return total;
}

static const void *write_strings(IM3Runtime runtime, void *_mem, const char *const *list, uint32_t count,
                                 uint32_t ptrs_offset, uint32_t buf_offset) {
    size_t mem_size = m3_GetMemorySizeAt(_mem);
    uint32_t total = strings_size(list, count);
    if ((uint64_t)ptrs_offset + (uint64_t)count * 4 > mem_size || (uint64_t)buf_offset + total > mem_size) {
        return m3Err_trapOutOfBoundsMemoryAccess;
    }
    uint8_t *mem = (uint8_t *)_mem;
    uint32_t cursor = buf_offset;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t ptr = cursor;
        memcpy(mem + ptrs_offset + i * 4, &ptr, 4);
        size_t len = strlen(list[i]) + 1;
        memcpy(mem + cursor, list[i], len);
        cursor += (uint32_t)len;
    }
    (void)runtime;
    return m3Err_none;
}

static m3ApiRawFunction(wasi_args_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, argv)
    m3ApiGetArg(uint32_t, argv_buf)
    const PocketWasmOptions *o = ctx_of(runtime)->options;
    M3Result r = write_strings(runtime, _mem, o->argv, o->argc, argv, argv_buf);
    if (r) m3ApiTrap(r);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_args_sizes_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArgMem(uint32_t *, argc)
    m3ApiGetArgMem(uint32_t *, buf_size)
    m3ApiCheckMem(argc, 4);
    m3ApiCheckMem(buf_size, 4);
    const PocketWasmOptions *o = ctx_of(runtime)->options;
    uint32_t count = o->argc, size = strings_size(o->argv, o->argc);
    memcpy(argc, &count, 4);
    memcpy(buf_size, &size, 4);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_environ_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, env)
    m3ApiGetArg(uint32_t, env_buf)
    const PocketWasmOptions *o = ctx_of(runtime)->options;
    M3Result r = write_strings(runtime, _mem, o->envp, o->envc, env, env_buf);
    if (r) m3ApiTrap(r);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_environ_sizes_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArgMem(uint32_t *, count_out)
    m3ApiGetArgMem(uint32_t *, size_out)
    m3ApiCheckMem(count_out, 4);
    m3ApiCheckMem(size_out, 4);
    const PocketWasmOptions *o = ctx_of(runtime)->options;
    uint32_t count = o->envc, size = strings_size(o->envp, o->envc);
    memcpy(count_out, &count, 4);
    memcpy(size_out, &size, 4);
    m3ApiReturn(WASI_ESUCCESS);
}

// MARK: - fd_*

typedef struct { uint32_t buf; uint32_t len; } wasi_iovec;

static m3ApiRawFunction(wasi_fd_write) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiGetArgMem(wasi_iovec *, iovs)
    m3ApiGetArg(uint32_t, iovs_len)
    m3ApiGetArgMem(uint32_t *, nwritten)
    m3ApiCheckMem(iovs, (uint64_t)iovs_len * sizeof(wasi_iovec));
    m3ApiCheckMem(nwritten, 4);
    Context *c = ctx_of(runtime);
    Buffer *target = fd == 1 ? &c->out : fd == 2 ? &c->err : NULL;
    if (!target) m3ApiReturn(WASI_EBADF);
    uint32_t total = 0;
    for (uint32_t i = 0; i < iovs_len; i++) {
        wasi_iovec v;
        memcpy(&v, &iovs[i], sizeof v);
        void *src = m3ApiOffsetToPtr(v.buf);
        m3ApiCheckMem(src, v.len);
        buffer_append(target, src, v.len);
        total += v.len;
    }
    memcpy(nwritten, &total, 4);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_fd_read) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiGetArgMem(wasi_iovec *, iovs)
    m3ApiGetArg(uint32_t, iovs_len)
    m3ApiGetArgMem(uint32_t *, nread)
    m3ApiCheckMem(iovs, (uint64_t)iovs_len * sizeof(wasi_iovec));
    m3ApiCheckMem(nread, 4);
    if (fd != 0) m3ApiReturn(WASI_EBADF);
    Context *c = ctx_of(runtime);
    const PocketWasmOptions *o = c->options;
    uint32_t total = 0;
    for (uint32_t i = 0; i < iovs_len; i++) {
        wasi_iovec v;
        memcpy(&v, &iovs[i], sizeof v);
        void *dst = m3ApiOffsetToPtr(v.buf);
        m3ApiCheckMem(dst, v.len);
        size_t remaining = o->stdin_len - c->stdin_pos;
        size_t n = v.len < remaining ? v.len : remaining;
        if (n) memcpy(dst, o->stdin_data + c->stdin_pos, n);
        c->stdin_pos += n;
        total += (uint32_t)n;
        if (n < v.len) break;
    }
    memcpy(nread, &total, 4);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_fd_close) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiReturn(fd <= 2 ? WASI_ESUCCESS : WASI_EBADF);
}

static m3ApiRawFunction(wasi_fd_seek) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiGetArg(int64_t, offset)
    m3ApiGetArg(uint32_t, whence)
    m3ApiGetArgMem(uint64_t *, result)
    m3ApiReturn(fd <= 2 ? WASI_ESPIPE : WASI_EBADF);
}

static m3ApiRawFunction(wasi_fd_fdstat_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiGetArgMem(uint8_t *, buf)
    m3ApiCheckMem(buf, 24);
    if (fd > 2) m3ApiReturn(WASI_EBADF);
    memset(buf, 0, 24);
    buf[0] = 2; // __WASI_FILETYPE_CHARACTER_DEVICE
    uint64_t rights = fd == 0 ? (1ull << 1) /* fd_read */ : (1ull << 6) /* fd_write */;
    memcpy(buf + 8, &rights, 8);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_fd_fdstat_set_flags) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiGetArg(uint32_t, flags)
    m3ApiReturn(fd <= 2 ? WASI_ESUCCESS : WASI_EBADF);
}

static m3ApiRawFunction(wasi_fd_filestat_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiGetArgMem(uint8_t *, buf)
    m3ApiCheckMem(buf, 64);
    if (fd > 2) m3ApiReturn(WASI_EBADF);
    memset(buf, 0, 64);
    buf[16] = 2; // filetype at offset 16
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_fd_prestat_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiGetArgMem(uint8_t *, buf)
    m3ApiReturn(WASI_EBADF); // No preopened directories.
}

static m3ApiRawFunction(wasi_fd_prestat_dir_name) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, fd)
    m3ApiGetArg(uint32_t, path)
    m3ApiGetArg(uint32_t, path_len)
    m3ApiReturn(WASI_EBADF);
}

static m3ApiRawFunction(wasi_path_open) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, dirfd)
    m3ApiGetArg(uint32_t, dirflags)
    m3ApiGetArg(uint32_t, path)
    m3ApiGetArg(uint32_t, path_len)
    m3ApiGetArg(uint32_t, oflags)
    m3ApiGetArg(uint64_t, rights_base)
    m3ApiGetArg(uint64_t, rights_inheriting)
    m3ApiGetArg(uint32_t, fdflags)
    m3ApiGetArg(uint32_t, fd_out)
    m3ApiReturn(WASI_ENOTCAPABLE);
}

// MARK: - clocks, random, scheduling

static m3ApiRawFunction(wasi_clock_time_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, clock_id)
    m3ApiGetArg(uint64_t, precision)
    m3ApiGetArgMem(uint64_t *, time_out)
    m3ApiCheckMem(time_out, 8);
    struct timespec ts;
    clockid_t id = clock_id == 0 ? CLOCK_REALTIME : CLOCK_MONOTONIC;
    if (clock_gettime(id, &ts) != 0) m3ApiReturn(WASI_EINVAL);
    uint64_t ns = (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
    memcpy(time_out, &ns, 8);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_clock_res_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArg(uint32_t, clock_id)
    m3ApiGetArgMem(uint64_t *, res_out)
    m3ApiCheckMem(res_out, 8);
    uint64_t res = 1000;
    memcpy(res_out, &res, 8);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_random_get) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArgMem(uint8_t *, buf)
    m3ApiGetArg(uint32_t, len)
    m3ApiCheckMem(buf, len);
    arc4random_buf(buf, len);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_sched_yield) {
    m3ApiReturnType(uint32_t)
    m3ApiReturn(WASI_ESUCCESS);
}

/// Supports clock subscriptions (sleep, capped at 1s per call) and reports fd subscriptions as ready.
static m3ApiRawFunction(wasi_poll_oneoff) {
    m3ApiReturnType(uint32_t)
    m3ApiGetArgMem(uint8_t *, in)
    m3ApiGetArgMem(uint8_t *, out)
    m3ApiGetArg(uint32_t, nsubscriptions)
    m3ApiGetArgMem(uint32_t *, nevents)
    m3ApiCheckMem(in, (uint64_t)nsubscriptions * 48);
    m3ApiCheckMem(out, (uint64_t)nsubscriptions * 32);
    m3ApiCheckMem(nevents, 4);
    uint64_t sleep_ns = UINT64_MAX;
    for (uint32_t i = 0; i < nsubscriptions; i++) {
        const uint8_t *sub = in + i * 48;
        uint8_t *event = out + i * 32;
        memset(event, 0, 32);
        memcpy(event, sub, 8); // userdata
        uint8_t tag = sub[8];
        event[10] = tag;       // type
        if (tag == 0) {
            uint64_t timeout;
            memcpy(&timeout, sub + 24, 8);
            uint16_t flags;
            memcpy(&flags, sub + 40, 2);
            if (flags & 1) { // absolute: treat as "now"
                timeout = 0;
            }
            if (timeout < sleep_ns) sleep_ns = timeout;
        }
    }
    if (sleep_ns != UINT64_MAX && sleep_ns > 0) {
        if (sleep_ns > 1000000000ull) sleep_ns = 1000000000ull;
        struct timespec ts = { (time_t)(sleep_ns / 1000000000ull), (long)(sleep_ns % 1000000000ull) };
        nanosleep(&ts, NULL);
    }
    memcpy(nevents, &nsubscriptions, 4);
    m3ApiReturn(WASI_ESUCCESS);
}

static m3ApiRawFunction(wasi_proc_exit) {
    m3ApiGetArg(uint32_t, code)
    Context *c = ctx_of(runtime);
    c->exit_code = (int32_t)code;
    c->exited = true;
    m3ApiTrap(m3Err_trapExit);
}

// MARK: - pocket.fetch

/// pocket.fetch(request_ptr, request_len) -> i32: length of the JSON response, or -1 on error.
static m3ApiRawFunction(pocket_fetch) {
    m3ApiReturnType(int32_t)
    m3ApiGetArgMem(uint8_t *, request)
    m3ApiGetArg(uint32_t, request_len)
    m3ApiCheckMem(request, request_len);
    Context *c = ctx_of(runtime);
    free(c->fetch_response);
    c->fetch_response = NULL;
    c->fetch_response_len = 0;
    if (!c->options->fetch) m3ApiReturn(-1);
    uint8_t *response = NULL;
    size_t response_len = 0;
    int32_t rc = c->options->fetch(c->options->fetch_userdata, request, request_len, &response, &response_len);
    if (rc != 0 || !response || response_len > INT32_MAX) {
        free(response);
        m3ApiReturn(-1);
    }
    c->fetch_response = response;
    c->fetch_response_len = response_len;
    m3ApiReturn((int32_t)response_len);
}

/// pocket.fetch_read(ptr, len) -> i32: copies the last fetch response into guest memory.
static m3ApiRawFunction(pocket_fetch_read) {
    m3ApiReturnType(int32_t)
    m3ApiGetArgMem(uint8_t *, dst)
    m3ApiGetArg(uint32_t, len)
    m3ApiCheckMem(dst, len);
    Context *c = ctx_of(runtime);
    size_t n = c->fetch_response_len < len ? c->fetch_response_len : len;
    if (n) memcpy(dst, c->fetch_response, n);
    m3ApiReturn((int32_t)n);
}

// MARK: - Runner

static M3Result link_all(IM3Module module) {
    static const char *w = "wasi_snapshot_preview1";
    struct { const char *name; const char *sig; M3RawCall fn; } table[] = {
        { "args_get", "i(ii)", &wasi_args_get },
        { "args_sizes_get", "i(ii)", &wasi_args_sizes_get },
        { "environ_get", "i(ii)", &wasi_environ_get },
        { "environ_sizes_get", "i(ii)", &wasi_environ_sizes_get },
        { "fd_write", "i(iiii)", &wasi_fd_write },
        { "fd_read", "i(iiii)", &wasi_fd_read },
        { "fd_close", "i(i)", &wasi_fd_close },
        { "fd_seek", "i(iIii)", &wasi_fd_seek },
        { "fd_fdstat_get", "i(ii)", &wasi_fd_fdstat_get },
        { "fd_fdstat_set_flags", "i(ii)", &wasi_fd_fdstat_set_flags },
        { "fd_filestat_get", "i(ii)", &wasi_fd_filestat_get },
        { "fd_prestat_get", "i(ii)", &wasi_fd_prestat_get },
        { "fd_prestat_dir_name", "i(iii)", &wasi_fd_prestat_dir_name },
        { "path_open", "i(iiiiiIIii)", &wasi_path_open },
        { "clock_time_get", "i(iIi)", &wasi_clock_time_get },
        { "clock_res_get", "i(ii)", &wasi_clock_res_get },
        { "random_get", "i(ii)", &wasi_random_get },
        { "sched_yield", "i()", &wasi_sched_yield },
        { "poll_oneoff", "i(iiii)", &wasi_poll_oneoff },
        { "proc_exit", "v(i)", &wasi_proc_exit },
    };
    for (size_t i = 0; i < sizeof table / sizeof table[0]; i++) {
        M3Result r = m3_LinkRawFunction(module, w, table[i].name, table[i].sig, table[i].fn);
        if (r && r != m3Err_functionLookupFailed) return r;
    }
    M3Result r = m3_LinkRawFunction(module, "pocket", "fetch", "i(ii)", &pocket_fetch);
    if (r && r != m3Err_functionLookupFailed) return r;
    r = m3_LinkRawFunction(module, "pocket", "fetch_read", "i(ii)", &pocket_fetch_read);
    if (r && r != m3Err_functionLookupFailed) return r;
    return m3Err_none;
}

static void set_error(PocketWasmResult *result, PocketWasmStatus status, const char *message) {
    result->status = status;
    snprintf(result->error, sizeof result->error, "%s", message ? message : "unknown error");
}

void pocket_wasm_run(const uint8_t *wasm, size_t wasm_len, const PocketWasmOptions *options, PocketWasmResult *result) {
    memset(result, 0, sizeof *result);
    Context ctx;
    memset(&ctx, 0, sizeof ctx);
    ctx.options = options;
    ctx.out.max = options->max_output ? options->max_output : (8u << 20);
    ctx.err.max = ctx.out.max;

    IM3Environment env = m3_NewEnvironment();
    if (!env) { set_error(result, POCKET_WASM_LOAD_ERROR, "cannot create environment"); return; }
    IM3Runtime runtime = m3_NewRuntime(env, 1024 * 1024, &ctx);
    if (!runtime) {
        m3_FreeEnvironment(env);
        set_error(result, POCKET_WASM_LOAD_ERROR, "cannot create runtime");
        return;
    }
    if (options->memory_limit) m3_SetResourceLimit(runtime, c_m3Limit_MemoryBytes, options->memory_limit);
    // Gas must be armed before compilation so the code is instrumented.
    if (options->gas_limit) m3_SetResourceLimit(runtime, c_m3Limit_GasUnits, options->gas_limit);

    IM3Module module = NULL;
    M3Result r = m3_ParseModule(env, &module, wasm, (uint32_t)wasm_len);
    // After m3_LoadModule the runtime owns the module, even on failure.
    if (!r) r = m3_LoadModule(runtime, module);
    if (!r) r = link_all(module);
    if (r) {
        set_error(result, POCKET_WASM_LOAD_ERROR, r);
        goto done;
    }

    IM3Function start = NULL;
    r = m3_FindFunction(&start, runtime, "_start");
    if (r || !start) {
        set_error(result, POCKET_WASM_NO_ENTRY, "module does not export _start (build a WASI command, e.g. wasm32-wasip1)");
        goto done;
    }

    r = m3_CallV(start);
    if (r == m3Err_trapExit || r == m3Err_trapWasiExit || ctx.exited) {
        result->status = POCKET_WASM_OK;
        result->exit_code = ctx.exit_code;
    } else if (r == m3Err_trapOutOfGas) {
        set_error(result, POCKET_WASM_OUT_OF_GAS, "execution budget exhausted");
    } else if (r) {
        M3ErrorInfo info;
        m3_GetErrorInfo(runtime, &info);
        char message[512];
        snprintf(message, sizeof message, "%s%s%s", r, info.message ? ": " : "", info.message ? info.message : "");
        set_error(result, POCKET_WASM_TRAP, message);
    } else {
        result->status = POCKET_WASM_OK;
    }

done:
    result->gas_used = m3_GetResourceUsage(runtime, c_m3Limit_GasUnits);
    result->stdout_data = ctx.out.data;
    result->stdout_len = ctx.out.len;
    result->stderr_data = ctx.err.data;
    result->stderr_len = ctx.err.len;
    free(ctx.fetch_response);
    m3_FreeRuntime(runtime);
    m3_FreeEnvironment(env);
}

void pocket_wasm_result_free(PocketWasmResult *result) {
    free(result->stdout_data);
    free(result->stderr_data);
    result->stdout_data = NULL;
    result->stderr_data = NULL;
}
