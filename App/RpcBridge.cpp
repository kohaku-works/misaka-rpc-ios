#include "RpcBridge.h"
#include "ggml-backend.h"
#include "ggml-rpc.h"
#include "ggml-cpu.h"
#include <cstdio>
extern "C" void misaka_start_rpc(const char *cache_dir) {
    ggml_backend_register(ggml_backend_cpu_reg());
    ggml_backend_register(ggml_backend_rpc_reg());
    ggml_backend_dev_t devs[16];
    size_t n = 0;
    for (size_t i = 0; i < ggml_backend_dev_count() && n < 16; i++) {
        ggml_backend_dev_t d = ggml_backend_dev_get(i);
        // CPU only: Metal init fails on A12 (iPhone XS), so GPU devices are excluded.
        if (ggml_backend_dev_type(d) == GGML_BACKEND_DEVICE_TYPE_CPU) {
            devs[n++] = d;
        }
    }
    printf("misaka rpc devices=%zu\n", n);
    ggml_backend_rpc_start_server("127.0.0.1:50052", cache_dir, 4, n, devs);
}
