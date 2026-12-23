#pragma once
#ifdef __cplusplus
extern "C" {
#endif
void misaka_start_rpc(const char *cache_dir);

// Resident-AI task inference (TaskBridge.cpp). Model: <Documents>/model.gguf
void misaka_task_init(const char *documents_dir);
int misaka_task_model_state(void); // 0 missing, 1 present, 2 loaded
char *misaka_task_infer(const char *prompt, int max_tokens, float temperature);
char *misaka_task_infer_grammar(const char *prompt, int max_tokens,
                                float temperature, const char *grammar);
const char *misaka_task_last_error(void);
void misaka_task_unload(void); // drop loaded model; next infer reloads from disk
void misaka_task_free_string(char *s);
#ifdef __cplusplus
}
#endif
