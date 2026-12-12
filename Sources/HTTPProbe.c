#include "HTTPProbe.h"
#include <curl/curl.h>
#include <pthread.h>
#include <string.h>

static pthread_once_t once = PTHREAD_ONCE_INIT;
static CURLcode initialized = CURLE_FAILED_INIT;
static void initialize(void) { initialized = curl_global_init(CURL_GLOBAL_DEFAULT); }
// The endpoint must return 204. Reject any response body.
static size_t reject_body(char *ptr, size_t n, size_t count, void *ctx) { return 0; }

struct cancellation { hm_cancel check; void *token; };
static int progress(void *context, curl_off_t a, curl_off_t b, curl_off_t c, curl_off_t d) {
    struct cancellation *state = context;
    return state->check(state->token);
}
int hm_request(const char *url, const char *binding, const char *expected,
               long *status, double *elapsed, int *matched, hm_cancel cancel, void *token) {
    struct cancellation state = {cancel, token};
    pthread_once(&once, initialize);
    if (initialized != CURLE_OK) return initialized;
    CURL *handle = curl_easy_init();
    if (!handle) return CURLE_FAILED_INIT;
    CURLcode code;
    char *local = NULL;
#define SET(k, v) do { code = curl_easy_setopt(handle, k, v); if (code != CURLE_OK) goto done; } while (0)
    SET(CURLOPT_NOPROGRESS, 0L);
    SET(CURLOPT_XFERINFOFUNCTION, progress);
    SET(CURLOPT_XFERINFODATA, &state);
    SET(CURLOPT_URL, url);
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_INTERFACE, binding);
    SET(CURLOPT_IPRESOLVE, CURL_IPRESOLVE_V4);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_TIMEOUT, 7L);
    SET(CURLOPT_CONNECTTIMEOUT, 4L);
    SET(CURLOPT_WRITEFUNCTION, reject_body);
    code = curl_easy_perform(handle);
    curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, status);
    curl_easy_getinfo(handle, CURLINFO_TOTAL_TIME, elapsed);
    if (curl_easy_getinfo(handle, CURLINFO_LOCAL_IP, &local) == CURLE_OK && local)
        *matched = strcmp(local, expected) == 0;
done:
    curl_easy_cleanup(handle);
    return code;
}
