#pragma once
typedef int (*hm_cancel)(void *);
int hm_request(const char *url, const char *binding, const char *expected,
               long *status, double *elapsed, int *matched, hm_cancel cancel, void *token);
