#include "gewu_llm.h"
#include <napi/native_api.h>
#include <cstring>
#include <exception>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
enum class Operation { GEWU_INIT, GEWU_ASK, GEWU_DESTROY };
struct Work {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    Operation operation;
    std::string args[2], result, error;
};

void Execute(napi_env, void* data)
{
    auto& work = *static_cast<Work*>(data);
    try {
        if (work.operation == Operation::GEWU_INIT) {
            work.result = Gewu::InitSession(work.args[0], work.args[1]);
        } else if (work.operation == Operation::GEWU_ASK) {
            work.result = Gewu::AskGewuLLM(work.args[0]);
        } else {
            Gewu::DestroySession();
        }
    } catch (const std::exception& error) {
        work.error = error.what();
    } catch (...) {
        work.error = "Unknown native failure";
    }
}

void Complete(napi_env env, napi_status status, void* data)
{
    std::unique_ptr<Work> work(static_cast<Work*>(data));
    napi_value value;
    if (status != napi_ok && work->error.empty()) {
        work->error = "Native operation was cancelled";
    }
    if (!work->error.empty()) {
        napi_value message;
        napi_create_string_utf8(env, work->error.c_str(), NAPI_AUTO_LENGTH, &message);
        napi_create_error(env, nullptr, message, &value);
        napi_reject_deferred(env, work->deferred, value);
    } else {
        napi_create_string_utf8(env, work->result.c_str(), NAPI_AUTO_LENGTH, &value);
        napi_resolve_deferred(env, work->deferred, value);
    }
    napi_delete_async_work(env, work->work);
}

napi_value Queue(napi_env env, napi_callback_info info, Operation operation, size_t count)
{
    napi_value args[2];
    size_t argc = 2;
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc != count) {
        napi_throw_type_error(env, nullptr, "Invalid number of native arguments");
        return nullptr;
    }
    auto work = std::make_unique<Work>();
    work->operation = operation;
    for (size_t i = 0; i < count; ++i) {
        size_t size = 0;
        if (napi_get_value_string_utf8(env, args[i], nullptr, 0, &size) != napi_ok || size > 65536) {
            napi_throw_type_error(env, nullptr, "Expected a UTF-8 string");
            return nullptr;
        }
        std::vector<char> text(size + 1);
        napi_get_value_string_utf8(env, args[i], text.data(), text.size(), &size);
        work->args[i].assign(text.data(), size);
    }
    napi_value promise, name;
    napi_create_promise(env, &work->deferred, &promise);
    napi_create_string_utf8(env, "gewullm", NAPI_AUTO_LENGTH, &name);
    napi_create_async_work(env, nullptr, name, Execute, Complete, work.get(), &work->work);
    napi_queue_async_work(env, work->work);
    work.release();
    return promise;
}

napi_value GewuInit(napi_env env, napi_callback_info info) { return Queue(env, info, Operation::GEWU_INIT, 2); }
napi_value GewuAsk(napi_env env, napi_callback_info info) { return Queue(env, info, Operation::GEWU_ASK, 1); }
napi_value GewuDestroy(napi_env env, napi_callback_info info) { return Queue(env, info, Operation::GEWU_DESTROY, 0); }

napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor methods[] = {
        {"gewuInit", nullptr, GewuInit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"gewuAsk", nullptr, GewuAsk, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"gewuDestroy", nullptr, GewuDestroy, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, sizeof(methods) / sizeof(methods[0]), methods);
    return exports;
}

napi_module module = {1, 0, nullptr, Init, "gewullm", nullptr, {0}};
}  // namespace

extern "C" __attribute__((constructor)) void RegisterGewuLLM()
{
    napi_module_register(&module);
}
