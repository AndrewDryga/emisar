#!/bin/bash
set -euo pipefail
# Every operation and projection stays inside the runner's hash-pinned script.
exec python3 -I - "$@" <<'PY'
import datetime as dt
import http.client
import json
import math
import os
import re
import ssl
import sys
from urllib.parse import urlencode

SITES = {
    "datadoghq.com", "us3.datadoghq.com", "us5.datadoghq.com", "datadoghq.eu",
    "ap1.datadoghq.com", "ap2.datadoghq.com", "uk1.datadoghq.com",
    "ddog-gov.com", "us2.ddog-gov.com",
}
MAX_BODY = 8 * 1024 * 1024


class Failure(Exception):
    pass


def request(path, parameters=None, method="GET", body=None):
    site = os.environ.get("DD_SITE", "datadoghq.com")
    if site not in SITES:
        raise Failure("DD_SITE must name a supported Datadog site.")
    headers = {"Accept": "application/json", "Content-Type": "application/json"}
    bearer = os.environ.get("DD_ACCESS_TOKEN", "")
    if bearer:
        if os.environ.get("DD_API_KEY") or os.environ.get("DD_APP_KEY"):
            raise Failure("Configure either Datadog OAuth or the API and application key pair.")
        if not re.fullmatch(r"[A-Za-z0-9._~+/-]{1,8192}={0,2}", bearer):
            raise Failure("DD_ACCESS_TOKEN is malformed.")
        headers["Authorization"] = "Bearer " + bearer
    for variable, name in (() if bearer else (("DD_API_KEY", "DD-API-KEY"), ("DD_APP_KEY", "DD-APPLICATION-KEY"))):
        value = os.environ.get(variable, "")
        if not re.fullmatch(r"[A-Za-z0-9._-]{1,512}", value):
            raise Failure(variable + " is missing or malformed.")
        headers[name] = value
    if parameters:
        path += "?" + urlencode({k: v for k, v in parameters.items() if v != ""})
    # HTTPSConnection contacts a fixed TLS origin directly. It does not follow redirects.
    tls_context = ssl.create_default_context(cafile=os.environ.get("SSL_CERT_FILE") or None)
    conn = http.client.HTTPSConnection("api." + site, context=tls_context, timeout=15)
    try:
        conn.request(method, path, body=None if body is None else json.dumps(body).encode(), headers=headers)
        response = conn.getresponse()
        if not 200 <= response.status < 300:
            if response.status == 400 and b"no valid indexes specified" in response.read(8192).lower():
                raise Failure("Datadog HTTP 400. No valid indexes are accessible for this search. Check product indexing and the credential’s data-access permissions.")
            reason = {400: "Invalid request or provider query.", 401: "Check both credentials and their site.",
                      403: "Check application scopes, service account permissions and product access.",
                      404: "Resource unavailable.", 409: "Resource conflict.", 429: "Rate limit reached."}
            raise Failure(f"Datadog HTTP {response.status}. " + reason.get(response.status, "Request rejected."))
        data = response.read(MAX_BODY + 1)
    finally:
        conn.close()
    if len(data) > MAX_BODY:
        raise Failure("Datadog response exceeds 8 MiB. Narrow the filter, time interval or scope.")
    return json.loads(data) if data else {}


def scalar(value, size=256):
    if isinstance(value, str):
        excerpt = value[:size]
        while len(json.dumps(excerpt, ensure_ascii=False).encode()) - 2 > size:
            excerpt = excerpt[:(len(excerpt) * 3) // 4]
        return excerpt if excerpt == value else excerpt + "…"
    if value is None or isinstance(value, (int, float, bool)):
        return value
    raise Failure("Unexpected Datadog scalar field.")


def fields(obj, names, size=256):
    return {name: scalar(obj.get(name), size) for name in names.split()}


def labels(values):
    return [scalar(x, 128) for x in (values or [])[:8]]


def identifier(value):
    if not isinstance(value, (int, str)) or not value or len(str(value)) > 1024:
        raise Failure("Missing or oversized Datadog resource ID.")
    return str(value)


def page(items, offset, limit, project, *, local=False, total=None):
    if not isinstance(items, list):
        raise Failure("Expected a Datadog result array.")
    offset, limit = int(offset), int(limit)
    rows = items[offset:offset+limit] if local else items[:limit]
    if local:
        total = len(items)
    end = offset + len(rows)
    # Some v1 endpoints supply only an array. A full last page may be followed by an empty page.
    more = end < total if total is not None else len(rows) == limit
    return {"items": [project(r) for r in rows], "next_offset": end if more and rows else None}


def attributes(row):
    return row["attributes"]


def relative_time(value, now):
    if value == "now":
        return now
    match = re.fullmatch(r"now-([1-9][0-9]{0,6})([smhdw])", value)
    if match:
        seconds = int(match[1]) * {"s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800}[match[2]]
        return now - dt.timedelta(seconds=seconds)
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))


def utc(value):
    return value.isoformat(timespec="milliseconds").replace("+00:00", "Z")


def interval(start, end):
    if int(start) >= int(end):
        raise Failure("from_ts must precede to_ts.")


def monitor(row):
    options = row.get("options") or {}
    return {**fields(row, "name type overall_state priority modified"), "id": identifier(row["id"]),
            "query": scalar(row.get("query"), 4096), "message": scalar(row.get("message"), 2048),
            "tags": labels(row.get("tags")), "thresholds": fields(options.get("thresholds") or {},
            "critical warning critical_recovery warning_recovery ok unknown"),
            "settings": fields(options, "notify_no_data no_data_timeframe on_missing_data renotify_interval evaluation_delay require_full_window")}


def dashboard(row):
    return {**fields(row, "title layout_type modified_at"), "id": identifier(row["id"])}


def widget(row):
    definition = row["definition"]
    queries = []
    for entry in (definition.get("requests") or [])[:4]:
        if not isinstance(entry, dict):
            continue
        if isinstance(entry.get("q"), str):
            queries.append(scalar(entry["q"], 512))
        for query in (entry.get("queries") or [])[:4]:
            if isinstance(query.get("query"), str):
                queries.append(scalar(query["query"], 512))
    return {**fields(definition, "title type"), "id": scalar(row.get("id")), "queries": queries[:4],
            "child_widgets": len(definition.get("widgets") or [])}


def downtime(row):
    a = attributes(row)
    schedule, selector = a.get("schedule") or {}, a.get("monitor_identifier") or {}
    return {"id": identifier(row["id"]), **fields(a, "scope status canceled created modified"),
            **fields(selector, "monitor_id"), "monitor_tags": labels(selector.get("monitor_tags")),
            **fields(schedule.get("current_downtime") or schedule, "start end"),
            "recurrences": [fields(r, "start duration rrule") for r in (schedule.get("recurrences") or [])[:4]]}


def slo(row):
    return {"id": identifier(row["id"]), **fields(row, "name type timeframe target_threshold"),
            "targets": [fields(t, "timeframe target warning") for t in (row.get("thresholds") or [])[:8]]}


def incident(row):
    a = attributes(row)
    return {"id": identifier(row["id"]), **fields(a, "public_id title state severity declared detected resolved customer_impacted")}


def sample_series(row):
    points = [p for p in row.get("pointlist") or [] if p[1] is not None]
    values = [p[1] for p in points]
    sample_count = min(len(points), 32)
    indices = [((len(points)-1)*i)//max(1,sample_count-1) for i in range(sample_count)]
    return {**fields(row, "metric scope interval"), "samples": [points[i] for i in indices],
            "point_count": len(values), "latest": points[-1] if points else None,
            "minimum": min(values) if values else None, "maximum": max(values) if values else None,
            "mean": math.fsum(values)/len(values) if values else None}


def telemetry(action, query, start, end, order, cursor, limit, *indexes):
    now = dt.datetime.now(dt.timezone.utc)
    start, end = relative_time(start, now), relative_time(end, now)
    if start >= end:
        raise Failure("from_time must precede to_time.")
    sort = "timestamp" if order == "ascending" else "-timestamp"
    if action == "events_search":
        response = request("/api/v2/events", {"filter[query]": query or "*", "filter[from]": int(start.timestamp()*1000),
                           "filter[to]": int(end.timestamp()*1000), "sort": sort, "page[cursor]": cursor, "page[limit]": limit})
    else:
        paging = {"limit": int(limit)}
        if cursor:
            paging["cursor"] = cursor
        body = {"filter": {"from": utc(start), "to": utc(end), "query": query or "*"}, "sort": sort, "page": paging}
        if indexes:
            body["filter"]["indexes"] = list(indexes)
        if action == "spans_search":
            body = {"data": {"type": "search_request", "attributes": body}}
        family = "logs" if action == "logs_search" else "spans"
        response = request(f"/api/v2/{family}/events/search", method="POST", body=body)
    rows = []
    for row in response["data"][:int(limit)]:
        a = attributes(row)
        item = {"id": identifier(row["id"]), "tags": labels(a.get("tags"))}
        if action == "logs_search":
            custom = a.get("attributes") or {}
            def nested(key, size=256):
                value = custom.get(key)
                if value is None:
                    value = custom
                    for part in key.split("."):
                        if not isinstance(value, dict):
                            return None
                        value = value.get(part)
                return scalar(value, size) if not isinstance(value, (list, dict)) else None
            item.update({"error_kind": nested("error.kind"), "error_message": nested("error.message", 1024),
                         "error_stack": nested("error.stack", 2048), "trace_id": nested("dd.trace_id") or nested("trace_id"),
                         "span_id": nested("dd.span_id") or nested("span_id"), "version": nested("version"),
                         "http_status": nested("http.status_code")})
        if action == "spans_search":
            item.update(fields(a, "trace_id span_id parent_id service resource_name host env type start_timestamp end_timestamp"))
        else:
            item.update(fields(a, "timestamp service status host"))
            item["message"] = scalar(a.get("message"), 1024)
            if action == "events_search":
                item.update(fields(a.get("attributes") or {}, "title service hostname status source_type_name monitor_id"))
        rows.append(item)
    meta = response.get("meta") or {}
    cursor = (meta.get("page") or {}).get("after")
    if cursor == "":
        cursor = None
    if cursor is not None and (not isinstance(cursor, str) or not re.fullmatch(r"[!-~]{1,32768}", cursor)):
        raise Failure("Unexpected Datadog continuation.")
    return {"items": rows, "next_page_cursor": cursor, "status": scalar(meta.get("status")),
            "from_time": utc(start), "to_time": utc(end)}


def run(action, argv):
    if action in ("monitors_search", "monitor_groups"):
        query, index, limit = argv
        groups = action == "monitor_groups"
        data = request("/api/v1/monitor/" + ("groups/" if groups else "") + "search",
                       {"query": query, "page": index, "per_page": limit})
        rows = data["groups" if groups else "monitors"][:int(limit)]
        result = []
        for row in rows:
            if groups:
                result.append({**fields(row,"monitor_id monitor_name group status last_triggered_ts last_nodata_ts"),
                               "group_tags": labels(row.get("group_tags"))})
            else:
                result.append({**fields(row,"name type status last_triggered_ts"), "id": identifier(row["id"]),
                               "tags": labels(row.get("tags"))})
        meta = data["metadata"]
        return {"items": result, "total": meta["total_count"],
                "next_page": int(index)+1 if int(index)+1 < meta["page_count"] else None}
    if action in ("metric_monitor_create", "metric_monitor_validate", "metric_monitor_update"):
        target, expression, comparator, threshold, *message = argv
        q = f"{expression} {comparator} {threshold}"
        path = "/api/v1/monitor"
        if action == "metric_monitor_update":
            path += "/" + target
            previous = request(path)
            if str(previous["id"]) != target or previous["type"] != "metric alert":
                raise Failure("Target must be the requested metric alert.")
            thresholds = dict((previous.get("options") or {}).get("thresholds") or {})
            thresholds["critical"] = float(threshold)
            return monitor(request(path, method="PUT", body={"query": q, "options": {"thresholds": thresholds}}))
        body = {"name": target, "type": "metric alert", "query": q, "message": message[0],
                "options": {"thresholds": {"critical": float(threshold)}}}
        if action == "metric_monitor_validate":
            request(path + "/validate", method="POST", body=body)
            return {"valid": True}
        return monitor(request(path, method="POST", body=body))
    if action in ("monitor_get", "monitor_rename", "monitor_delete"):
        path = "/api/v1/monitor/" + argv[0]
        if action == "monitor_delete":
            return {"deleted_id": identifier(request(path, method="DELETE")["deleted_monitor_id"])}
        if action == "monitor_rename":
            return monitor(request(path, method="PUT", body={"name": argv[1]}))
        return monitor(request(path))
    if action == "downtimes_list":
        off, limit = argv
        data = request("/api/v2/downtime", {"page[offset]": off, "page[limit]": limit})
        return page(data["data"], off, limit, downtime)
    if action == "downtime_create":
        mid, scope, duration = argv
        end = dt.datetime.now(dt.timezone.utc) + dt.timedelta(minutes=int(duration))
        a = {"monitor_identifier": {"monitor_id": int(mid)}, "scope": scope, "schedule": {"end": utc(end)}}
        return downtime(request("/api/v2/downtime", method="POST", body={"data": {"type": "downtime", "attributes": a}})["data"])
    if action in ("downtime_get", "downtime_cancel"):
        path = "/api/v2/downtime/" + argv[0]
        if action == "downtime_cancel":
            request(path, method="DELETE")
            return {"canceled_id": argv[0]}
        return downtime(request(path)["data"])
    if action == "dashboards_list":
        off, limit = argv
        return page(request("/api/v1/dashboard", {"start": off, "count": limit})["dashboards"], off, limit, dashboard)
    if action == "dashboard_get":
        did, off, limit = argv
        row = request("/api/v1/dashboard/" + did)
        return {**dashboard(row), "description": scalar(row.get("description"), 1024),
                **page(row["widgets"], off, limit, widget, local=True)}
    if action in ("dashboard_create", "dashboard_copy_with_metric"):
        title, q = argv[-2:]
        w = {"definition": {"type": "timeseries", "requests": [{"q": q, "display_type": "line"}]}}
        body = {"title": title, "layout_type": "ordered", "widgets": []}
        if action == "dashboard_copy_with_metric":
            source = request("/api/v1/dashboard/" + argv[0])
            if (str(source["id"]) != argv[0] or source["layout_type"] != "ordered" or
                    source.get("reflow_type") == "fixed" or source.get("tabs") or
                    any(item.get("layout") for item in source["widgets"])):
                raise Failure("Copy requires an ordered auto-layout dashboard without tabs.")
            # Group widgets can contain nested widgets. Their IDs belong to the source dashboard.
            def copy_widget(item):
                definition = dict(item["definition"])
                if definition.get("type") == "group":
                    definition["widgets"] = [copy_widget(child) for child in definition["widgets"]]
                return {"definition": definition}
            body["widgets"] = [copy_widget(item) for item in source["widgets"]]
            for field in ("description", "template_variables", "template_variable_presets"):
                if source.get(field) is not None:
                    body[field] = source[field]
        body["widgets"].append(w)
        row = request("/api/v1/dashboard", method="POST", body=body)
        return dashboard(row)
    if action == "dashboard_delete":
        return {"deleted_id": identifier(request("/api/v1/dashboard/" + argv[0], method="DELETE")["deleted_dashboard_id"])}
    if action == "dashboard_lists":
        off, limit = argv
        rows = request("/api/v1/dashboard/lists/manual")["dashboard_lists"]
        return page(rows, off, limit, lambda r: fields(r, "id name dashboard_count modified"), local=True)
    if action in ("dashboard_list_items", "dashboard_list_add", "dashboard_list_remove"):
        list_id, second, third = argv
        path = f"/api/v2/dashboard/lists/manual/{list_id}/dashboards"
        if action == "dashboard_list_items":
            return page(request(path)["dashboards"], second, third,
                        lambda r: fields(r, "id type title modified is_shared"), local=True)
        add = action == "dashboard_list_add"
        body = {"dashboards": [{"id": second, "type": third}]}
        data = request(path, method="POST" if add else "DELETE", body=body)
        changed = data["added_dashboards_to_list" if add else "deleted_dashboards_from_list"]
        return {"list_id": list_id, "dashboard_id": second, "changed": any(r["id"] == second for r in changed)}
    if action == "metrics_list":
        query, cursor, limit = argv
        data = request("/api/v2/metrics", {"filter[metrics.id]": query, "page[size]": limit, "page[cursor]": cursor})
        nxt = (data.get("meta") or {}).get("pagination", {}).get("next_cursor")
        if nxt == "":
            nxt = None
        if nxt is not None and (not isinstance(nxt, str) or not re.fullmatch(r"[!-~]{1,32768}", nxt)):
            raise Failure("Unexpected metric continuation.")
        return {"items": [{"name": identifier(r["id"]), "type": scalar(r.get("type"))} for r in data["data"][:int(limit)]],
                "next_page_cursor": nxt}
    if action == "metric_metadata":
        return fields(request("/api/v1/metrics/" + argv[0]), "type unit per_unit short_name integration statsd_interval description", 1024)
    if action == "metric_query":
        q, start, end, off, limit = argv
        interval(start, end)
        data = request("/api/v1/query", {"from": start, "to": end, "query": q})
        if data.get("status") != "ok" or data.get("error"):
            raise Failure("Datadog rejected the metric query.")
        return {"from_ts": int(start), "to_ts": int(end), **page(data["series"], off, limit, sample_series, local=True)}
    if action in ("logs_search", "spans_search", "events_search"):
        return telemetry(action, *argv)
    if action == "log_indexes":
        rows = request("/api/v1/logs/config/indexes")["indexes"]
        return page(rows, *argv, lambda row: fields(row, "name num_retention_days num_flex_logs_retention_days daily_limit is_rate_limited"), local=True)
    if action == "logs_count_by_facet":
        q, start, end, facet, limit, *indexes = argv
        now = dt.datetime.now(dt.timezone.utc)
        start, end = relative_time(start, now), relative_time(end, now)
        if start >= end:
            raise Failure("from_time must precede to_time.")
        log_filter = {"query": q or "*", "from": utc(start), "to": utc(end)}
        if indexes:
            log_filter["indexes"] = indexes
        data = request("/api/v2/logs/analytics/aggregate", method="POST",
                       body={"filter": log_filter,
                             "compute": [{"aggregation": "count", "type": "total"}],
                             "group_by": [{"facet": facet, "limit": int(limit)}]})
        return {"items": [{"value": scalar(r["by"].get(facet)), "count": scalar(r["computes"]["c0"])}
                          for r in data["data"]["buckets"][:int(limit)]], "status": scalar((data.get("meta") or {}).get("status"))}
    if action == "hosts_list":
        q, sort, off, limit = argv
        data = request("/api/v1/hosts", {"filter": q, "sort_field": sort, "start": off, "count": limit})
        return page(data["host_list"], off, limit,
                    lambda r: {**fields(r, "id aws_id host_name name up is_muted last_reported_time"),
                               **fields(r.get("metrics") or {}, "cpu iowait load")}, total=data.get("total_matching"))
    if action == "services_list":
        name, off, limit = argv
        data = request("/api/v2/catalog/entity", {"filter[kind]": "service", "filter[name]": name,
                       "page[offset]": off, "page[limit]": limit})
        return page(data["data"], off, limit, lambda r: {"id": identifier(r["id"]),
                    **fields(attributes(r), "name namespace displayName owner kind")})
    if action == "slos_list":
        q, off, limit = argv
        data = request("/api/v1/slo", {"query": q, "offset": off, "limit": limit})
        return page(data["data"], off, limit, slo, total=((data.get("metadata") or {}).get("page") or {}).get("total_filtered_count"))
    if action == "slo_get":
        row = request("/api/v1/slo/" + argv[0])["data"]
        return {**slo(row), "description": scalar(row.get("description"), 1024), "tags": labels(row.get("tags")),
                "monitor_ids": (row.get("monitor_ids") or [])[:64], **fields(row.get("query") or {}, "numerator denominator", 1024)}
    if action == "slo_history":
        sid, start, end, off, limit = argv
        interval(start, end)
        data = request(f"/api/v1/slo/{sid}/history", {"from_ts": start, "to_ts": end})
        if data.get("errors"):
            raise Failure("Datadog could not calculate SLO history for this interval.")
        hist = data["data"]
        def measurement(row):
            return {**fields(row,"name group sli_value uptime preview"), "error_budget_remaining":
                    fields(row.get("error_budget_remaining") or {}, "7d 30d 90d custom")}
        return {"overall": measurement(hist["overall"]), **page(hist.get("groups") or [], off, limit, measurement, local=True)}
    if action == "incidents_list":
        off, limit = argv
        data = request("/api/v2/incidents", {"page[offset]": off, "page[size]": limit})
        return page(data["data"], off, limit, incident)
    if action == "incident_get":
        row = request("/api/v2/incidents/" + argv[0])["data"]
        return {**incident(row), **fields(attributes(row), "customer_impact_scope customer_impact_start customer_impact_end time_to_detect time_to_repair time_to_resolve", 1024)}
    if action == "synthetics_search":
        q, off, limit = argv
        data = request("/api/v1/synthetics/tests/search", {"text": q, "start": off, "count": limit, "include_full_config": "false"})
        return page(data["tests"], off, limit, lambda r: {**fields(r, "public_id name type subtype status monitor_id"),
                                                          "locations": labels(r.get("locations"))})
    if action == "synthetics_results":
        tid, typ, start, end, off, limit = argv
        interval(start, end)
        prefix = "browser/" if typ == "browser" else ""
        data = request(f"/api/v1/synthetics/tests/{prefix}{tid}/results", {"from_ts": int(start)*1000, "to_ts": int(end)*1000})
        return {"last_timestamp_fetched": scalar(data.get("last_timestamp_fetched")),
                **page(data["results"], off, limit, lambda r: {**fields(r, "result_id status check_time probe_dc"),
                     **fields(r.get("result") or {}, "passed duration error_count step_count_completed step_count_total")}, local=True)}
    raise Failure("Unknown Datadog operation.")


try:
    print(json.dumps(run(sys.argv[1], sys.argv[2:]), ensure_ascii=False, allow_nan=False, separators=(",", ":")))
except Failure as exc:
    print(str(exc), file=sys.stderr)
    sys.exit(1)
except (OSError, http.client.HTTPException):
    print("Datadog HTTPS request failed. Check regional connectivity and TLS trust.", file=sys.stderr)
    sys.exit(1)
except (ValueError, TypeError, KeyError, IndexError, OverflowError, AttributeError, RecursionError):
    print("Invalid arguments or unexpected Datadog response shape.", file=sys.stderr)
    sys.exit(1)
PY
