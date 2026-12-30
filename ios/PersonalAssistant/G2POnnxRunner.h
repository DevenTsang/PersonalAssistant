#ifndef G2POnnxRunner_h
#define G2POnnxRunner_h

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct G2POnnxSession G2POnnxSession;

// Loads g2p.onnx from an in-memory buffer. Returns NULL on failure and writes a message to err.
G2POnnxSession *g2p_onnx_create(const void *model_data, size_t model_len, char *err, size_t err_len);
void g2p_onnx_destroy(G2POnnxSession *session);

// Runs one sentence. All arrays use the exported g2pS-1M input layout; out_logp must hold P * n_labels floats.
// Returns 0 on success, non-zero on failure (message in err).
int g2p_onnx_run(G2POnnxSession *session,
                 int64_t *char_ids, int64_t T,
                 int64_t *poly_ids, int64_t *positions, int64_t P,
                 float *char_lat,
                 int64_t *sent_spans, int64_t S,
                 int64_t *lex_items, float *lex_tiling,
                 int64_t n_labels,
                 float *out_logp,
                 char *err, size_t err_len);

#ifdef __cplusplus
}
#endif

#endif
