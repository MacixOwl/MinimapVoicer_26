#include "gewu_llm.h"

#include <future>
#include <mutex>

#include <nlohmann/json.hpp>
#include <qos/qos.h>

// hilog requires LOG_DOMAIN/LOG_TAG to be defined before including log.h,
// otherwise the tag is NULL and all native logs are silently dropped.
#undef LOG_DOMAIN
#define LOG_DOMAIN 0x0201
#undef LOG_TAG
#define LOG_TAG "GEWU_LLM"
#include <hilog/log.h>

#define GEWU_LOGD(fmt, ...) OH_LOG_DEBUG(LOG_APP, fmt, ##__VA_ARGS__)
#define GEWU_LOGI(fmt, ...) OH_LOG_INFO(LOG_APP, fmt, ##__VA_ARGS__)
#define GEWU_LOGW(fmt, ...) OH_LOG_WARN(LOG_APP, fmt, ##__VA_ARGS__)
#define GEWU_LOGE(fmt, ...) OH_LOG_ERROR(LOG_APP, fmt, ##__VA_ARGS__)

using json = nlohmann::json;

namespace {

constexpr unsigned int INDENT = 2;
constexpr const char* MODEL_BASE_PATH = "/data/storage/el2/base/files/";

std::mutex g_mutex;
OH_QoS_GewuSession g_session = -1;
std::string g_result;
OH_QoS_GewuRequest g_request;

std::promise<std::string> g_promise;
std::future<std::string> g_future;

void OnChatResponse(void* context, const char* response)
{
    /* Response format:
        {
            "message": {
                "role": "assistant",
                "content": "..."
            },
            "finish_reason": null  // 'stop' on the last token
        }
    */
    if (!response) return;
    json resp;
    try {
        // Gewu service may deliver malformed chunks; a C++ exception here
        // would terminate the whole app. Skip the bad chunk instead.
        resp = json::parse(response);
    } catch (const std::exception& error) {
        GEWU_LOGE("invalid response chunk, skipped: %{public}s", error.what());
        return;
    }

    // Accumulate streaming content
    if (resp.contains("message") && resp["message"].contains("content") &&
        resp["message"]["content"].is_string()) {
        g_result += resp["message"]["content"].get<std::string>();
    }

    if (resp.contains("finish_reason") && !resp["finish_reason"].is_null()) {
        GEWU_LOGI("stream finished, total %{public}zu chars", g_result.size());
        g_promise.set_value(g_result);
        g_result.clear();
    }
}

}  // anonymous namespace

namespace Gewu {

std::string InitSession(const std::string& modelId, const std::string& device)
{
    std::lock_guard<std::mutex> lock(g_mutex);

    if (g_session != -1) {
        GEWU_LOGI("reusing existing session %d", g_session);
        return "ok";
    }

    GEWU_LOGI("modelId=%{public}s device=%{public}s", modelId.c_str(), device.c_str());

    // Full path: /data/storage/el2/base/files/ + modelId
    std::string modelPath = std::string(MODEL_BASE_PATH) + modelId + "/";
    GEWU_LOGI("model path: %{public}s", modelPath.c_str());

    json attrJson = {
        {"model", modelPath},
        {"eval_settings", {{"backend", device}}}
    };
    std::string attrStr = attrJson.dump(INDENT);
    GEWU_LOGI("creating session: %{public}s", attrStr.c_str());

    OH_QoS_GewuCreateSessionResult createResult = OH_QoS_GewuCreateSession(attrStr.c_str());
    if (createResult.error != OH_QOS_GEWU_OK) {
        GEWU_LOGE("create session failed, error=%d", static_cast<int>(createResult.error));
        return "";
    }

    g_session = createResult.session;
    GEWU_LOGI("session %d created", g_session);
    return "ok";
}

std::string AskGewuLLM(const std::string& inputJson)
{
    std::lock_guard<std::mutex> lock(g_mutex);

    if (g_session == -1) {
        return R"({"code":3,"reason":"session not initialised"})";
    }

    // Parse input to extract model type and device for session init
    json input;
    try {
        input = json::parse(inputJson);
    } catch (const std::exception& error) {
        GEWU_LOGE("invalid request json: %{public}s", error.what());
        return R"({"code":4,"reason":"invalid request json"})";
    }
    std::string modelType = input.value("type", "qwen3vl");
    std::string device = input.value("device", "knpu");

    // Build the full request with session attributes
    // (InitSession is called before AskGewuLLM in the NAPI layer)

    GEWU_LOGI("submit request, %{public}zu bytes", inputJson.size());
    GEWU_LOGI("request json: %{public}s", inputJson.c_str());

    auto submitRet = OH_QoS_GewuSubmitRequest(
        g_session, inputJson.c_str(), OnChatResponse, nullptr);
    if (submitRet.error != OH_QOS_GEWU_OK) {
        GEWU_LOGE("submit failed, error=%d", static_cast<int>(submitRet.error));
        return R"({"code":2,"reason":"submit request failed"})";
    }

    g_request = submitRet.request;
    g_result.clear();
    g_promise = std::promise<std::string>();
    g_future = g_promise.get_future();

    GEWU_LOGI("waiting for result...");
    std::string result = g_future.get();

    GEWU_LOGI("result: %{public}zu chars", result.size());
    GEWU_LOGI("result content: %{public}s", result.c_str());

    // Session stays alive for the whole battle: created once at init,
    // reused by every request, and destroyed only by DestroySession().

    json resp = {{"code", 0}, {"content", result}};
    return resp.dump(INDENT);
}

void DestroySession()
{
    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_session != -1) {
        GEWU_LOGI("destroying session %d", g_session);
        OH_QoS_GewuAbortRequest(g_session, g_request);
        OH_QoS_GewuDestroySession(g_session);
        g_session = -1;
    }
}

}  // namespace Gewu
