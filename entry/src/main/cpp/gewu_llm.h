#pragma once
#include <string>

namespace Gewu {

/**
 * Initialize a Gewu session for the given model directory and device.
 *
 * @param modelId  Model directory name under /data/storage/el2/base/files/
 * @param device   Backend device, e.g. "knpu"
 * @return         "ok" on success, empty string on failure.
 */
std::string InitSession(const std::string& modelId, const std::string& device);

/**
 * Submit a JSON request to the Gewu session and wait for the complete response.
 *
 * @param inputJson  Full request JSON string (messages, stream, type, device, etc.)
 * @return           JSON result: {"code": 0, "content": "..."} on success,
 *                   or {"code": N, "reason": "..."} on error.
 */
std::string AskGewuLLM(const std::string& inputJson);

/** Abort any pending request and destroy the session. */
void DestroySession();

}  // namespace Gewu
