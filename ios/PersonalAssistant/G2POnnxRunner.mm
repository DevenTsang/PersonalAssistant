#import "G2POnnxRunner.h"

#include <algorithm>
#include <cstring>
#include <exception>
#include <memory>
#include <string>
#include <vector>

#include <onnxruntime/onnxruntime_cxx_api.h>

struct G2POnnxSession {
    std::unique_ptr<Ort::Env> env;
    std::unique_ptr<Ort::Session> session;
    Ort::MemoryInfo memInfo{nullptr};
};

static void set_err(char *err, size_t errLen, const std::string &msg) {
    if (!err || errLen == 0) return;
    size_t n = std::min(msg.size(), errLen - 1);
    memcpy(err, msg.data(), n);
    err[n] = '\0';
}

G2POnnxSession *g2p_onnx_create(const void *model_data, size_t model_len, char *err, size_t err_len) {
    try {
        if (!model_data || model_len == 0) {
            set_err(err, err_len, "empty model buffer");
            return nullptr;
        }
        auto *s = new G2POnnxSession();
        s->env = std::make_unique<Ort::Env>(ORT_LOGGING_LEVEL_ERROR, "g2p");
        s->memInfo = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
        Ort::SessionOptions opts;
        opts.SetIntraOpNumThreads(2);
        opts.SetInterOpNumThreads(1);
        opts.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);
        s->session = std::make_unique<Ort::Session>(*s->env, model_data, model_len, opts);
        return s;
    } catch (const Ort::Exception &e) {
        set_err(err, err_len, std::string("ORT ") + e.what());
    } catch (const std::exception &e) {
        set_err(err, err_len, e.what());
    } catch (...) {
        set_err(err, err_len, "unknown ORT error");
    }
    return nullptr;
}

void g2p_onnx_destroy(G2POnnxSession *session) {
    delete session;
}

int g2p_onnx_run(G2POnnxSession *s,
                 int64_t *char_ids, int64_t T,
                 int64_t *poly_ids, int64_t *positions, int64_t P,
                 float *char_lat,
                 int64_t *sent_spans, int64_t S,
                 int64_t *lex_items, float *lex_tiling,
                 int64_t n_labels,
                 float *out_logp,
                 char *err, size_t err_len) {
    if (!s || !s->session) {
        set_err(err, err_len, "session not loaded");
        return -1;
    }
    try {
        const int64_t charShape[2] = {1, T};
        const int64_t polyShape[2] = {1, P};
        const int64_t latShape[3] = {1, T, 4};
        const int64_t spanShape[3] = {1, S, 2};
        const int64_t itemShape[4] = {1, P, 8, 4};
        const int64_t tileShape[4] = {1, P, 8, 3};

        std::vector<Ort::Value> inputs;
        inputs.reserve(7);
        inputs.push_back(Ort::Value::CreateTensor<int64_t>(s->memInfo, char_ids, (size_t)T, charShape, 2));
        inputs.push_back(Ort::Value::CreateTensor<int64_t>(s->memInfo, poly_ids, (size_t)P, polyShape, 2));
        inputs.push_back(Ort::Value::CreateTensor<int64_t>(s->memInfo, positions, (size_t)P, polyShape, 2));
        inputs.push_back(Ort::Value::CreateTensor<float>(s->memInfo, char_lat, (size_t)T * 4, latShape, 3));
        inputs.push_back(Ort::Value::CreateTensor<int64_t>(s->memInfo, sent_spans, (size_t)S * 2, spanShape, 3));
        inputs.push_back(Ort::Value::CreateTensor<int64_t>(s->memInfo, lex_items, (size_t)P * 32, itemShape, 4));
        inputs.push_back(Ort::Value::CreateTensor<float>(s->memInfo, lex_tiling, (size_t)P * 24, tileShape, 4));

        const char *inNames[7] = {"char_ids", "poly_ids", "positions", "char_lat", "sent_spans", "lex_items", "lex_tiling"};
        const char *outNames[1] = {"logp"};
        auto outputs = s->session->Run(Ort::RunOptions{nullptr}, inNames, inputs.data(), inputs.size(), outNames, 1);
        if (outputs.empty()) {
            set_err(err, err_len, "empty ORT output");
            return -2;
        }
        const float *data = outputs[0].GetTensorMutableData<float>();
        memcpy(out_logp, data, sizeof(float) * (size_t)P * (size_t)n_labels);
        return 0;
    } catch (const Ort::Exception &e) {
        set_err(err, err_len, std::string("ORT ") + e.what());
    } catch (const std::exception &e) {
        set_err(err, err_len, e.what());
    } catch (...) {
        set_err(err, err_len, "unknown ORT error");
    }
    return -3;
}
