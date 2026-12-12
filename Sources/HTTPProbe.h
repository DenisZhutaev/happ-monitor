#pragma once
int hm_request(const char *url, const char *binding, const char *expected,
               long *status, double *elapsed, int *matched);
