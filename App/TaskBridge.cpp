#include "RpcBridge.h"
#include "llama.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <vector>

// Resident-AI task inference for Misaka XS.
// Model file: <Documents>/model.gguf (not bundled). CPU only (A12 Metal fails).
// One request at a time; the Swift task server serializes calls.

static std::mutex g_mu;
static std::string g_model_path;
static llama_model * g_model = nullptr;
static llama_context * g_ctx = nullptr;
static std::string g_load_error;

static bool file_exists(const std::string & p) {
    struct stat st;
    return stat(p.c_str(), &st) == 0 && st.st_size > 0;
}

extern "C" void misaka_task_init(const char * documents_dir) {
    std::lock_guard<std::mutex> lock(g_mu);
    g_model_path = std::string(documents_dir) + "/model.gguf";
    printf("misaka task model path=%s exists=%d\n", g_model_path.c_str(),
           file_exists(g_model_path) ? 1 : 0);
}

// 0 = model file missing, 1 = present (not necessarily loaded), 2 = loaded
extern "C" int misaka_task_model_state(void) {
    std::lock_guard<std::mutex> lock(g_mu);
    if (g_model) return 2;
    if (!g_model_path.empty() && file_exists(g_model_path)) return 1;
    return 0;
}

static bool ensure_loaded_locked() {
    if (g_model && g_ctx) return true;
    if (g_model_path.empty() || !file_exists(g_model_path)) {
        g_load_error = "model_not_found: place model.gguf in Documents";
        return false;
    }
    llama_backend_init();
    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = 0; // CPU only on A12
    g_model = llama_model_load_from_file(g_model_path.c_str(), mp);
    if (!g_model) {
        g_load_error = "model_load_failed";
        return false;
    }
    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = 2048;
    cp.n_batch = 512;
    cp.n_threads = 4;
    cp.n_threads_batch = 4;
    g_ctx = llama_init_from_model(g_model, cp);
    if (!g_ctx) {
        g_load_error = "context_init_failed";
        llama_model_free(g_model);
        g_model = nullptr;
        return false;
    }
    g_load_error.clear();
    return true;
}

static std::string apply_template_locked(const std::string & prompt) {
    const char * tmpl = llama_model_chat_template(g_model, nullptr);
    if (!tmpl) return prompt;
    llama_chat_message msgs[1] = {{"user", prompt.c_str()}};
    std::vector<char> buf(prompt.size() + 1024);
    int32_t n = llama_chat_apply_template(tmpl, msgs, 1, true, buf.data(),
                                          (int32_t)buf.size());
    if (n < 0) return prompt;
    if (n > (int32_t)buf.size()) {
        buf.resize(n);
        n = llama_chat_apply_template(tmpl, msgs, 1, true, buf.data(),
                                      (int32_t)buf.size());
        if (n < 0) return prompt;
    }
    return std::string(buf.data(), n);
}

// Returns malloc'd UTF-8 text, or nullptr on error (see misaka_task_last_error).
extern "C" char * misaka_task_infer(const char * prompt, int max_tokens,
                                    float temperature) {
    std::lock_guard<std::mutex> lock(g_mu);
    if (!ensure_loaded_locked()) return nullptr;
    if (max_tokens <= 0) max_tokens = 128;
    if (max_tokens > 1024) max_tokens = 1024;

    const llama_vocab * vocab = llama_model_get_vocab(g_model);
    std::string text = apply_template_locked(prompt ? prompt : "");

    std::vector<llama_token> tokens(text.size() + 16);
    int32_t n_tok = llama_tokenize(vocab, text.c_str(), (int32_t)text.size(),
                                   tokens.data(), (int32_t)tokens.size(),
                                   true, true);
    if (n_tok < 0) {
        tokens.resize(-n_tok);
        n_tok = llama_tokenize(vocab, text.c_str(), (int32_t)text.size(),
                               tokens.data(), (int32_t)tokens.size(),
                               true, true);
        if (n_tok < 0) { g_load_error = "tokenize_failed"; return nullptr; }
    }
    tokens.resize(n_tok);
    if ((int)tokens.size() + max_tokens > (int)llama_n_ctx(g_ctx)) {
        g_load_error = "prompt_too_long_for_context";
        return nullptr;
    }

    llama_memory_clear(llama_get_memory(g_ctx), true);

    llama_sampler * smpl = llama_sampler_chain_init(
        llama_sampler_chain_default_params());
    if (temperature <= 0.0f) {
        llama_sampler_chain_add(smpl, llama_sampler_init_greedy());
    } else {
        llama_sampler_chain_add(smpl, llama_sampler_init_temp(temperature));
        llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));
    }

    std::string out;
    llama_batch batch = llama_batch_get_one(tokens.data(), (int32_t)tokens.size());
    for (int i = 0; i < max_tokens; i++) {
        if (llama_decode(g_ctx, batch) != 0) {
            g_load_error = "decode_failed";
            llama_sampler_free(smpl);
            return nullptr;
        }
        llama_token id = llama_sampler_sample(smpl, g_ctx, -1);
        if (llama_vocab_is_eog(vocab, id)) break;
        char piece[256];
        int32_t pn = llama_token_to_piece(vocab, id, piece, sizeof(piece), 0, false);
        if (pn > 0) out.append(piece, pn);
        llama_sampler_accept(smpl, id);
        batch = llama_batch_get_one(&id, 1);
    }
    llama_sampler_free(smpl);
    g_load_error.clear();
    char * result = (char *)malloc(out.size() + 1);
    memcpy(result, out.c_str(), out.size() + 1);
    return result;
}

// Called after a model upload replaces Documents/model.gguf.
extern "C" void misaka_task_unload(void) {
    std::lock_guard<std::mutex> lock(g_mu);
    if (g_ctx) { llama_free(g_ctx); g_ctx = nullptr; }
    if (g_model) { llama_model_free(g_model); g_model = nullptr; }
    g_load_error.clear();
}

extern "C" const char * misaka_task_last_error(void) {
    return g_load_error.c_str();
}

extern "C" void misaka_task_free_string(char * s) { free(s); }
