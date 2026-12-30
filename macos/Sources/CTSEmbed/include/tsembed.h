#ifndef TAILREMOTE_TSEMBED_H
#define TAILREMOTE_TSEMBED_H

/* Embedded Tailscale node (tsnet) built from ../../../tsembed as libtsembed.a.
 * All functions return 0 on success and -1 on failure (see tsembed_last_error),
 * except the ones returning strings, which return NULL on failure.
 * Returned strings are owned by the caller and released with tsembed_free. */

char *tsembed_last_error(void);
void tsembed_free(char *p);
int tsembed_start(char *dir, char *hostname, char *auth_key, char *control_url);
int tsembed_close(void);
char *tsembed_status_json(void);
int tsembed_serve_https(int port, char *target, char *proxy_key);
int tsembed_udp_relay_start(int local_port);
int tsembed_udp_relay_stop(int local_port);

#endif
