# Nginx JSON Access Logs with Request Timing + Trace IDs

Date: 2026-04-20

## Goal

Replace the image-baked plaintext nginx access log used by `magento-nginx-blue`
and `magento-nginx-green` with a structured JSON access log that carries:

- Per-request wall-clock time (`request_time`) and upstream response time
  (`upstream_response_time`).
- Two correlation ids: the ALB-injected trace id (`X-Amzn-Trace-Id`) and an
  nginx-local request id (`$request_id`).
- The fields already present in the current plaintext `main` format.

The change ships entirely via Kubernetes `ConfigMap` updates — no image
rebuild, no cross-repo coordination. After rollout, the existing Grafana Logs
Explorer dashboard parses the JSON without losing any existing panel.

This spec is written to be implemented by a plan (and then by an executor) as
an isolated change on a feature branch cut from `origin/stage`, opened as an
MR against `stage` in parallel to the Prometheus PVC spec.

---

## Current state (why this is a change, not a new feature)

1. **Log format is invisible to us.** `cluster/base/nginx-configmap.yaml`
   defines only the server block (`default.conf`) and `fastcgi_params` — they
   are mounted into the container via `subPath`. The http-level `log_format`
   and `access_log` directives come from the image's baked-in `nginx.conf`,
   which is not in this repo. `cluster/base/configmaps.yaml:53` declares a
   `log_format main` in a global nginx.conf but that file is **not mounted**
   — it is stale / unused.

2. **No correlation id in the current format.** Even though ALB injects
   `X-Amzn-Trace-Id` on every forwarded request, nginx is not logging it.
   Support today cannot correlate an nginx line to the ALB access log or to
   a downstream PHP log.

3. **No timings in the current format.** Operators cannot see from nginx
   logs how long a slow request spent in nginx vs. in php-fpm; they have to
   reach for php-fpm slowlog or APM data that isn't wired up yet.

4. **ALB access logs are not enabled.** `X-Amzn-Trace-Id` is therefore the
   only signal we have today that joins ALB-side data to cluster-side data.
   Using it now also keeps the door open for enabling ALB access logs later
   without a second schema migration.

---

## Architecture

### Files changed

| File | Change |
|---|---|
| `cluster/base/nginx-configmap.yaml` | Add `log-format.conf` key (same content) to both color configmaps; update each `default.conf` server block to set `access_log ... json_access` and `add_header X-Request-ID $request_id always;` |
| `cluster/base/magento-web-deployment-blue.yaml` | Add a third `volumeMounts` entry for `log-format.conf` → `/etc/nginx/conf.d/00-log-format.conf` |
| `cluster/base/magento-web-deployment-green.yaml` | Same as blue |
| `cluster/observability/grafana-dashboards/logs-explorer.json` | Nginx panel adds `\| json` parser stage; `request_time`, `upstream_response_time`, `trace_id`, `request_id` exposed as detected fields |

No new files. No other parts of the platform touched.

### Why `00-` prefix on the conf.d file

Nginx processes `/etc/nginx/conf.d/*.conf` in lexical order, all inside the
http block. The image's own `default.conf` is mounted over by our per-color
configmap (which keeps the `default.conf` name), and our `log_format` must be
parsed before any server block tries to reference it via `access_log
<format>`. Prefixing the new file with `00-` guarantees load order even if
the image ever adds a `conf.d/10-*.conf` later.

### Why override `access_log` in the server block, not the http block

We cannot touch the http-level `access_log` without replacing the image's
`nginx.conf`. An `access_log` directive inside a server block fully overrides
the http-level value **for that server**. Our server block already exists in
`default.conf` — adding one line (`access_log /var/log/nginx/access.log
json_access;`) inside it is surgical.

### The log_format

```nginx
log_format json_access escape=json
  '{'
    '"time":"$time_iso8601",'
    '"remote_addr":"$remote_addr",'
    '"trace_id":"$http_x_amzn_trace_id",'
    '"request_id":"$request_id",'
    '"method":"$request_method",'
    '"uri":"$request_uri",'
    '"status":$status,'
    '"body_bytes_sent":$body_bytes_sent,'
    '"request_time":$request_time,'
    '"upstream_response_time":"$upstream_response_time",'
    '"upstream_addr":"$upstream_addr",'
    '"upstream_status":"$upstream_status",'
    '"http_referer":"$http_referer",'
    '"http_user_agent":"$http_user_agent",'
    '"http_x_forwarded_for":"$http_x_forwarded_for"'
  '}';
```

Notes on field shape:

- `escape=json` is required so embedded quotes/backslashes in headers do not
  break parsing. Numeric fields (`status`, `body_bytes_sent`, `request_time`)
  are not wrapped in quotes so they remain numeric in Loki.
- `upstream_response_time` and `upstream_addr` are intentionally quoted
  strings. Nginx emits them as comma-separated lists when a request touches
  multiple upstreams or gets retried, and `$upstream_response_time` can be
  `-` when no upstream was reached. Keeping them as strings avoids JSON
  parse failures in those cases; Loki's `| unwrap duration(request_time)`
  still works for the numeric form on `request_time`.
- `trace_id` falls back to empty string when `X-Amzn-Trace-Id` is absent
  (direct pod curl, port-forward, health check from kubelet). That is
  expected and correct — `request_id` still uniquely identifies the
  request.

### Client-facing response header

```nginx
add_header X-Request-ID $request_id always;
```

`always` ensures the header is set even on 4xx/5xx responses. Operators can
grab the id from a failing browser request and grep Loki with
`{component="nginx"} | json | request_id="<value>"`.

### Rollout mechanics

`magento-nginx-config-{blue,green}` are plain `ConfigMap` objects, not
`configMapGenerator` (which would hash-suffix the name and trigger a
restart). A `kubectl apply -k cluster/overlay` will update the ConfigMap
in-place, and the running pods will **not** restart. We therefore kick both
deployments explicitly after apply:

```bash
kubectl rollout restart deployment/magento-nginx-blue
kubectl rollout restart deployment/magento-nginx-green
```

Blue and green are restarted separately (not in parallel in the same
command) so the active color always has a healthy replica serving. Each
rollout waits for `rollout status` to return 0 before the next.

### Grafana dashboard update

`cluster/observability/grafana-dashboards/logs-explorer.json` today renders
the nginx panel as:

```json
{"expr": "{namespace=\"default\", container=\"nginx\", pod=~\"magento-nginx-${color}-.*\"}"}
```

Change to:

```json
{"expr": "{namespace=\"default\", container=\"nginx\", pod=~\"magento-nginx-${color}-.*\"} | json"}
```

That is the only dashboard edit. The Logs panel will then surface
`request_time`, `upstream_response_time`, `status`, `trace_id`,
`request_id`, etc. as detected fields the user can sort / filter in the UI.
Additional timing-specific panels (p95 `request_time` over time, error rate
by `status >= 500`) are **out of scope** for this spec and tracked as a
follow-up.

---

## Rollback

1. Revert the commit.
2. `kubectl apply -k cluster/overlay` (ConfigMap reverts to pre-change
   content, deployments revert to two-volume mount spec).
3. `kubectl rollout restart deployment/magento-nginx-{blue,green}`.

The image's original log_format takes over immediately after the new
`00-log-format.conf` file disappears from `/etc/nginx/conf.d/`. Loki keeps
ingesting — old-format plaintext lines and new-format JSON lines coexist in
the log store; dashboards remain functional because Loki's `| json` stage
on a non-JSON line yields empty detected fields, not a parse error.

---

## Verification (evidence before marking done)

Every item must be demonstrated, not asserted:

1. **ConfigMap applied cleanly.**
   `kubectl get cm magento-nginx-config-blue -o yaml | grep -A1 log-format.conf`
   must show the new key.

2. **Volume mount present.**
   `kubectl get deploy magento-nginx-blue -o yaml | grep 00-log-format.conf`
   must return a match.

3. **nginx picked up the format.**
   `kubectl exec deploy/magento-nginx-blue -- nginx -T 2>&1 | grep json_access`
   must show both the `log_format json_access` line and
   `access_log /var/log/nginx/access.log json_access;`.

4. **JSON is actually being written.**
   `kubectl exec deploy/magento-nginx-blue -- sh -c 'tail -f /var/log/nginx/access.log'`
   while curl-ing `https://stg-magento-blue.example.com/` from a second
   terminal. First logged line must be valid JSON and must include non-empty
   `request_id` and (under ALB) non-empty `trace_id`.

5. **Client sees the header.**
   `curl -I https://stg-magento-blue.example.com/ | grep X-Request-ID`
   must return one line with a 32-hex id.

6. **End-to-end correlation.**
   Capture the `X-Request-ID` from (5), then in Grafana Explore run:
   `{component="nginx", color="blue"} | json | request_id="<captured>"`
   — must return exactly the line from step 4.

7. **Green follows.**
   Repeat steps 3–6 for `magento-nginx-green`. Both colors must emit the
   new format independently.

8. **Grafana Logs Explorer dashboard.**
   Load the dashboard, switch the `color` dropdown between blue and green,
   confirm the nginx panel still renders and shows JSON-detected fields in
   the log row expander.

If any of these fails, the task is not done — the fix is the task, not a
follow-up.

---

## Out of scope

- **ALB access log enablement** (S3 bucket + bucket policy + ALB attribute
  update) — separate ask; not required for this spec to deliver value.
- **PHP/Magento request_id propagation** — making PHP log the same
  `$http_x_request_id` value it receives from nginx on each FastCGI call.
  Would close the last correlation gap but requires Magento application
  changes; separate ticket.
- **New Grafana panels** (p95 request_time timeseries, top-N slow uris) —
  spec-level follow-up once operators confirm the field shape is what they
  want in practice.
- **Timing SLO alerts** — needs Prometheus retention > 1 day first (see
  companion spec `2026-04-20-prometheus-pvc-design.md`).

---

## Dependencies

None. This spec is independent of the Prometheus PVC spec and the two
branches can merge in either order.
