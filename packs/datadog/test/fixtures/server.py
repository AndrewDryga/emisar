"""TLS model for Datadog's v1/v2 endpoints. Every case starts with fresh resource state."""
import datetime as dt
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import ssl
from urllib.parse import urlsplit, parse_qs

ROOT = Path(__file__).parent
SLO = "a" * 32
UUID = "b1b69328-ac5f-4a3e-a11c-e5318246797a"
DASH = "abc-def-123"
LONG_CURSOR = "A9+/" * 1534
PRIVATE = "packtest-canary-datadog-hidden-74d3"
METRIC = "avg:system.cpu.user{env:prod}"
EXPRESSION = "avg(last_5m):" + METRIC
MONITOR = {"id": 42, "type": "metric alert", "name": "API saturation", "overall_state": "Alert",
           "query": EXPRESSION + " > 90", "message": "Review latency", "options": {"notify_no_data": True,
           "thresholds": {"critical": 90, "warning": 75}}, "tags": ["service:api"]}
WIDGET = {"id": 18, "definition": {"type": "timeseries", "title": "CPU",
          "requests": [{"queries": [{"query": METRIC, "name": "q1"}]}]}}
DASHBOARD = {"id": DASH, "title": "Operations", "layout_type": "ordered", "widgets": [WIDGET]}
MEMBER = {"id": DASH, "title": "Operations", "type": "custom_timeboard"}
DOWNTIME = {"id": UUID, "type": "downtime", "attributes": {"status": "active", "scope": "env:staging",
            "schedule": {"end": "2026-12-15T00:00:00Z"}, "monitor_identifier": {"monitor_id": 42}}}
OBJECTIVE = {"id": SLO, "name": "API availability", "type": "metric",
             "thresholds": [{"timeframe": "30d", "target": 99.95, "warning": 99.99}],
             "query": {"numerator": "sum:requests.ok{*}.as_count()", "denominator":"sum:requests.all{*}.as_count()"}}
INCIDENT = {"id": UUID, "attributes": {"public_id": 97, "title": "Elevated latency", "state": "active",
            "severity": "SEV-2", "customer_impacted": True, "customer_impact_scope": "API requests",
            "fields": {"notes": PRIVATE}}}
TEST = {"public_id": DASH, "type": "api", "name": "API reachability", "status": "live",
        "config": {"request": {"headers": {"X-Test": PRIVATE}}}, "monitor_id": 42}
START = "2026-01-01T00:00:00.000Z"
END = "2026-01-01T01:00:00.000Z"

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def dispatch(self):
        path, query = urlsplit(self.path).path, {k: v[0] for k,v in parse_qs(urlsplit(self.path).query).items()}
        length = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(length)) if length else None
        if path == "/health":
            return {}
        if path == "/fixture/state":
            return self.server.state
        assert self.headers.get("Host") == "api.datadoghq.com"
        bearer = self.headers.get("Authorization")
        valid = (bearer == "Bearer packtest-canary-datadog-oauth-ab91" and not self.headers.get("DD-API-KEY") and not self.headers.get("DD-APPLICATION-KEY")) if bearer else (
            self.headers.get("DD-API-KEY") == "packtest-canary-datadog-api-e84c" and self.headers.get("DD-APPLICATION-KEY") == "packtest-canary-datadog-app-1b32")
        if not valid:
            self.send_json(403, {"errors": [PRIVATE]}); return None
        s = self.server.state
        method = self.command
        if path in ("/api/v1/monitor/search", "/api/v1/monitor/groups/search"):
            assert method == "GET" and query["query"] == "status:Alert"
            index, limit = int(query["page"]), int(query["per_page"])
            row = {"id": 42+index, "status": "Alert", "name": "API saturation", "type": "metric alert"}
            groups = path.endswith("groups/search")
            return {"metadata": {"total_count": 2, "page_count": 2, "page": index, "per_page": limit},
                    "groups" if groups else "monitors": [{"group": "host:node-1", "monitor_id":42, "status":"Alert"} if groups else row]}
        if path in ("/api/v1/monitor", "/api/v1/monitor/validate"):
            assert method == "POST" and body == {"type":"metric alert","query":EXPRESSION+" > 95","name":"Capacity",
                         "message":"Inspect API", "options":{"thresholds":{"critical":95}}}
            if path.endswith("validate"):
                return {}
            s["new_monitor"] = {"id":43, **body}
            return s["new_monitor"]
        if path == "/api/v1/monitor/42":
            if method == "GET":
                return s["monitor"]
            if method == "DELETE":
                assert not query
                del s["monitor"]
                return {"deleted_monitor_id":42}
            assert method == "PUT"
            if set(body) == {"name"}:
                s["monitor"]["name"] = body["name"]
            else:
                assert set(body) == {"query","options"} and set(body["options"]) == {"thresholds"}
                s["monitor"]["query"] = body["query"]
                s["monitor"]["options"].update(body["options"])
            return s["monitor"]
        if path == "/api/v2/downtime":
            if method == "GET":
                assert query == {"page[offset]":"0","page[limit]":"10"}
                return {"data":[s["downtime"]]}
            assert method == "POST" and body["data"]["type"]=="downtime"
            attr = body["data"]["attributes"]
            assert attr["monitor_identifier"]=={"monitor_id":42} and attr["scope"]=="env:staging" and set(attr["schedule"])=={"end"}
            end = dt.datetime.fromisoformat(attr["schedule"]["end"].replace("Z","+00:00"))
            assert 3540 < (end-dt.datetime.now(dt.timezone.utc)).total_seconds() < 3660
            s["new_downtime"] = {"type":"downtime","id":UUID, "attributes": attr}
            return {"data":s["new_downtime"]}
        if path == "/api/v2/downtime/"+UUID:
            if method=="GET":
                return {"data":s["downtime"]}
            assert method=="DELETE"
            del s["downtime"]
            self.send_json(204,None);return None
        if path == "/api/v1/dashboard":
            if method=="GET":
                assert query == {"start":"0","count":"10"}
                return {"dashboards":[s["dashboard"]]}
            assert method=="POST" and body["layout_type"]=="ordered" and body["widgets"][-1]["definition"]["requests"][0]["q"]==METRIC
            s["new_dashboard"] = {"id":"foo-123-bar",**body}
            return s["new_dashboard"]
        if path == "/api/v1/dashboard/"+DASH:
            if method=="GET":
                return s["dashboard"]
            assert method=="DELETE"
            del s["dashboard"]
            return {"deleted_dashboard_id":DASH}
        if path == "/api/v1/dashboard/lists/manual":
            return {"dashboard_lists":[{"id":123,"name":"Operations","dashboard_count":1}]}
        if path == "/api/v2/dashboard/lists/manual/123/dashboards":
            if method=="GET":
                return {"dashboards":s["members"], "total":len(s["members"])}
            member={"id":DASH if method=="DELETE" else "foo-123-bar","type":"custom_timeboard"}
            assert body=={"dashboards":[member]}
            if method=="DELETE":
                s["members"]=[r for r in s["members"] if r["id"]!=member["id"]]
                return {"deleted_dashboards_from_list":[member]}
            assert method=="POST"
            s["members"].append(member)
            return {"added_dashboards_to_list":[member]}
        if path == "/api/v2/metrics":
            if query.get("filter[metrics.id]")=="large.cursor":
                nxt = LONG_CURSOR if "page[cursor]" not in query else ""
                assert nxt or query.get("page[cursor]") == LONG_CURSOR
                return {"data":[{"id":"large.first" if nxt else "large.next","type":"metrics"}],
                        "meta":{"pagination":{"next_cursor":nxt}}}
            assert query.get("filter[metrics.id]")=="system.cpu" and query["page[size]"]=="1"
            second=query.get("page[cursor]")=="after+/="
            return {"data":[{"id":"system.cpu.idle" if second else "system.cpu.user","type":"metrics"}],
                    "meta":{"pagination":{"next_cursor":None if second else "after+/="}}}
        if path=="/api/v1/metrics/system.cpu.user":
            return {"type":"gauge","unit":"percent","integration":"system","description":"Busy time"}
        if path=="/api/v1/query":
            assert query=={"query":METRIC,"from":"1767225600","to":"1767229200"}
            return {"status":"ok","series":[{"metric":"system.cpu.user","scope":"env:prod","interval":60,
                    "pointlist":[[1767225600000,10],[1767225660000,None],[1767225720000,20]]}]}
        if path in ("/api/v2/events","/api/v2/spans/events/search","/api/v2/logs/events/search"):
            if path.endswith("events"):
                assert method=="GET" and query=={"filter[query]":"service:api","filter[from]":"1767225600000",
                       "filter[to]":"1767229200000","sort":"-timestamp","page[limit]":"10"}
                attr={"attributes":{"title":"Deployed","source_type_name":"github"},"message":"API v2 deployed"}
                cursor="next+/="
            else:
                assert method=="POST"
                if "/spans/" in path:
                    assert body["data"]["type"]=="search_request"
                    body=body["data"]["attributes"]
                expected={"filter":{"from":START,"to":END,"query":"service:api"},"sort":"-timestamp","page":{"limit":10}}
                if body.get("page",{}).get("cursor")=="next+/=":
                    expected["page"]["cursor"]="next+/="
                if "indexes" in body["filter"]:
                    if body["filter"]["indexes"] == ["unavailable"]:
                        self.send_json(400, {"errors":["invalid_argument(No valid indexes specified)",PRIVATE]}); return None
                    expected["filter"]["indexes"] = ["main", "prod-*"]
                assert body==expected
                cursor=None if "cursor" in expected["page"] else "next+/="
                attr={"message":"slow checkout","timestamp":END,"service":"api","attributes":{"authorization":PRIVATE,"error":{"kind":"Timeout","message":"upstream failed","stack":"api.call:31"},"dd.trace_id":"321","dd":{"span_id":"654"},"http":{"status_code":503},"version":"2026.1"}}
                if "/spans/" in path: attr.update({"trace_id":"321","span_id":"654","resource_name":"GET /checkout","custom":{"secret":PRIVATE}})
            return {"data":[{"id":"entry2" if cursor is None else "entry1","attributes":attr}],"meta":{"status":"done","page":{"after":cursor}}}
        if path == "/api/v1/logs/config/indexes":
            return {"indexes":[{"name":"main","num_retention_days":15,"daily_limit":120000,
                                "filter":{"query":PRIVATE},"exclusion_filters":[{"name":PRIVATE}]}]}
        if path == "/api/v2/logs/analytics/aggregate":
            assert method=="POST" and body=={"filter":{"from":START,"to":END,"query":"service:api","indexes":["main","prod-*"]},
                   "compute":[{"aggregation":"count","type":"total"}],"group_by":[{"facet":"service","limit":10}]}
            return {"data":{"buckets":[{"by":{"service":"api"},"computes":{"c0":12}}]}}
        if path == "/api/v1/hosts":
            assert query=={"filter":"env:prod","sort_field":"name","start":"0","count":"10"}
            return {"host_list":[{"name":"node1","up":True,"metrics":{"cpu":55,"iowait":1,"load":0.8},"meta":{"other":PRIVATE}}],"total_matching":1}
        if path == "/api/v2/catalog/entity":
            assert query=={"filter[name]":"payments","filter[kind]":"service","page[offset]":"0","page[limit]":"10"}
            return {"data":[{"id":UUID,"attributes":{"name":"payments","owner":"team-pay","kind":"service"}}]}
        if path == "/api/v1/slo":
            assert query=={"query":"API","offset":"0","limit":"10"}
            return {"data":[OBJECTIVE],"metadata":{"page":{"total_filtered_count":1}}}
        if path == "/api/v1/slo/"+SLO:
            return {"data":OBJECTIVE}
        if path == "/api/v1/slo/"+SLO+"/history":
            assert query=={"from_ts":"1767225600","to_ts":"1767229200"}
            return {"data":{"overall":{"sli_value":99.99,"error_budget_remaining":{"30d":64}},
                            "groups":[{"group":"zone:a","sli_value":99.98}]}}
        if path == "/api/v2/incidents":
            assert query=={"page[offset]":"0","page[size]":"10"}
            return {"data":[INCIDENT]}
        if path == "/api/v2/incidents/"+UUID:
            return {"data":INCIDENT}
        if path == "/api/v1/synthetics/tests/search":
            assert query=={"text":"state:live","include_full_config":"false","start":"0","count":"10"}
            return {"tests":[TEST]}
        if path in ("/api/v1/synthetics/tests/"+DASH+"/results","/api/v1/synthetics/tests/browser/"+DASH+"/results"):
            assert query=={"from_ts":"1767225600000","to_ts":"1767229200000"}
            return {"last_timestamp_fetched":1767229200000,"results":[{"result_id":"145","status":0,"probe_dc":"aws:eu-west-1",
                    "result":{"passed":True,"duration":145,"requestHeaders":PRIVATE}}]}
        raise AssertionError("Unexpected fixture route")

    def send_json(self, status, value):
        self.send_response(status)
        self.send_header("Content-Type","application/json")
        self.end_headers()
        if value is not None:self.wfile.write(json.dumps(value).encode())

    def handle_request(self):
        try:
            value=self.dispatch()
            if value is not None:self.send_json(200,value)
        except (AssertionError, KeyError, TypeError, ValueError):
            self.send_json(400,{"errors":["request contract mismatch",PRIVATE]})
    do_POST=do_GET=do_PUT=do_DELETE=handle_request

if __name__=="__main__":
    server=ThreadingHTTPServer(("",443),Handler)
    server.state={"monitor":MONITOR,"dashboard":DASHBOARD,"downtime":DOWNTIME,
                  "members":[MEMBER,{"id":"other","type":"custom_timeboard"}]}
    context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(ROOT/"server.crt", ROOT/"server-key.fixture")
    server.socket=context.wrap_socket(server.socket,server_side=True)
    server.serve_forever()
