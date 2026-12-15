"""Isolated HTTPS model of Jira v3, Agile and enhanced Software API operations."""
import base64
import json
import os
import re
import ssl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


def document(text):
    return {"type": "doc", "version": 1, "content": [{"type": "paragraph", "content": [{"type": "text", "text": text}]}]}


USER = {"accountId": "557058:aa-bb", "displayName": "Ops engineer", "active": True,
        "emailAddress": "packtest-canary-jira-hidden-ab123"}
PROJECT = {"id": "100", "key": "ENG", "name": "Engineering", "projectTypeKey": "software", "lead": USER}
TYPE = {"id": "10001", "name": "Task", "subtask": False}
FIELD = {"name": "Release train", "required": True, "schema": {"type": "option"},
         "allowedValues": [{"id": "4", "value": "Weekly"}], "operations": ["set"]}
STATUS = {"id": "3", "name": "In Progress"}
ISSUE = {"id": "10007", "key": "ENG-7", "fields": {"summary": "Investigate rollout", "status": STATUS,
         "project": PROJECT, "assignee": USER, "issuetype": TYPE, "description": document("Deploy stalled"),
         "customfield_10010": {"id": "4", "value": "Weekly"}, "issuelinks": [{"id": "99", "type": {"name": "Blocks"}, "outwardIssue": {"key": "ENG-8"}}]}}
SPRINT = {"id": 11, "name": "Stability week", "state": "future", "originBoardId": 7}
COMMENT = {"id": "20", "body": document("First observation"), "author": USER, "updated": "2027-01-03"}
WORKLOG = {"id": "44", "started": "2027-01-04T09:00:00.000+0000", "timeSpentSeconds": 3600, "author": USER}
LINK = {"id": "3", "name": "Blocks", "inward": "is blocked by", "outward": "blocks"}
TRANSITION = {"id": "31", "name": "Start", "to": STATUS, "fields": {"customfield_10010": FIELD}}
AGILE = "/rest/agile/1.0"
SOFT = "/rest/software/1.0"
API = "/rest/api/3"
I = API + "/issue/ENG-7"
SUMMARY = "summary,issuetype,status,priority,assignee,updated,created"
# Each case starts a new service. Probes read stored resource state independently of the action response.
issues = {"ENG-7": ISSUE}
comments = {"20": COMMENT}
sprints = {11: SPRINT}
worklogs = {"44": WORKLOG}
links = {"99": LINK}
membership = {"ENG-7": 3}
collections = {
    API+"/project/search": ("values", PROJECT), API+"/issue/createmeta/ENG/issuetypes": ("issueTypes", TYPE),
    API+"/issue/createmeta/ENG/issuetypes/10001": ("fields", {**FIELD, "fieldId":"customfield_10010"}),
    API+"/priority/search": ("values", {"id":"2","name":"High"}), API+"/resolution/search": ("values", {"id":"1","name":"Done"}),
    API+"/project/ENG/component": ("values", {"id":"12","name":"Rollout controller"}),
    API+"/project/ENG/version": ("values", {"id":"12","name":"v2","released":False}),
    API+"/filter/search": ("values", {"id":"12","name":"Active rollout","jql":"project = ENG"}),
    I+"/comment": ("comments",COMMENT), I+"/worklog": ("worklogs",WORKLOG),
    I+"/changelog": ("values",{"id":"30","author":USER,"items":[{"field":"summary","fromString":"Old","toString":"New"}]}),
    AGILE+"/board": ("values",{"id":7,"name":"Platform","type":"scrum"}),
    AGILE+"/board/7/sprint": ("values",SPRINT)
}


class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args):
        pass

    def send_json(self, code, obj=None):
        body = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_request(self):
        target = urlsplit(self.path)
        route = target.path
        params = {k:v[0] for k,v in parse_qs(target.query).items()}
        verb = self.command
        if route == "/health":
            return self.send_json(200,{"healthy":True})
        if route == "/state":
            return self.send_json(200,{"issues":issues,"comments":comments,"worklogs":worklogs,
                                      "sprints":sprints,"links":links,"membership":membership})
        basic = base64.b64encode(b"fixture@example.com:packtest-canary-jira-api-932bc").decode()
        if self.headers.get("Authorization") != "Basic "+basic:
            return self.send_json(401,{"errorMessages":["packtest-canary-jira-hidden-ab123"]})
        if self.headers.get("Host") == "api.atlassian.com":
            prefix = "/ex/jira/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
            if not route.startswith(prefix+"/"):
                return self.send_json(404)
            route = route[len(prefix):]
        body = json.loads(self.rfile.read(int(self.headers['Content-Length']))) if int(self.headers.get('Content-Length',0)) else {}
        try:
            code, obj = self.dispatch(verb,route,params,body)
        except (AssertionError, KeyError, ValueError, TypeError):
            code,obj=400,{"errorMessages":["packtest-canary-jira-hidden-ab123"]}
        return self.send_json(code,obj)

    def dispatch(self,verb,path,q,b):
        simple_board_errors = {
            SOFT + "/board/8/backlog": "Backlogs are not supported on this board",
            AGILE + "/board/8/sprint": "The board does not support sprints",
            SOFT + "/board/9/backlog": "packtest-canary-jira-hidden-ab123",
        }
        if verb == "GET" and path in simple_board_errors:
            assert self.headers.get("X-Force-Accept-Language") == "true"
            assert self.headers.get("Accept-Language") == "en-US"
            return 400, {"errorMessages": [simple_board_errors[path]], "errors": {}}
        if path == API+"/issue/ENG-401":
            return 403,{"errorMessages":["packtest-canary-jira-hidden-ab123"]}
        if path == API+"/issue/ENG-302":
            self.send_response(302)
            self.send_header("Location","https://redirect.invalid/")
            self.end_headers()
            raise ConnectionAbortedError()
        if verb=="GET" and path in collections:
            name,value=collections[path]
            assert q["startAt"].isdigit() and int(q["maxResults"]) in range(1,101)
            if path == AGILE+"/board" and "projectKeyOrId" in q:
                assert q["projectKeyOrId"]=="ENG"
            if path.endswith("/filter/search"):
                assert q["expand"]=="jql"
            return 200,{name:[value] if q["startAt"]=="0" else [],"total":1,"startAt":int(q["startAt"]),"maxResults":int(q["maxResults"])}
        if verb=="GET":
            if path==API+"/myself":return 200,USER
            if path==API+"/project/ENG":return 200,{**PROJECT,"issueTypes":[TYPE]}
            if path==API+"/user/assignable/search":
                assert q["project"]=="ENG" and q["query"]=="rollout"
                return 200,[USER]
            if path==I:
                assert "fields" in q
                return 200,{"id":ISSUE["id"],"key":ISSUE["key"],"fields":{k:v for k,v in ISSUE["fields"].items() if k in q["fields"].split(",")}}
            if path==I+"/editmeta":return 200,{"fields":{"customfield_10010":FIELD}}
            if path==I+"/transitions":
                assert q["expand"]=="transitions.fields"
                return 200,{"transitions":[TRANSITION]}
            if path==API+"/issueLinkType":return 200,{"issueLinkTypes":[LINK]}
            if path==AGILE+"/board/7/configuration":
                return 200,{"id":7,"filter":{"id":"4"},"columnConfig":{"columns":[{"name":"Doing","statuses":[{"id":"3"}]}]}}
            if path==AGILE+"/sprint/11":return 200,SPRINT
        if (verb=="POST" and path==API+"/search/jql") or (verb=="GET" and path in (
            SOFT+"/board/7/issue",SOFT+"/board/7/backlog",SOFT+"/sprint/11/issue")):
            query=b if verb=="POST" else q
            assert query["fields"]==(SUMMARY.split(",") if verb=="POST" else SUMMARY)
            assert 1<=int(query["maxResults"])<=100
            if verb=="POST":assert query["jql"]=="project = ENG ORDER BY updated DESC"
            if "nextPageToken" in query:
                assert query["nextPageToken"]=="second:page+/="
                return 200,{"issues":[{**ISSUE,"key":"ENG-8"}],"isLast":True}
            return 200,{"issues":[ISSUE],"nextPageToken":"second:page+/=","isLast":False}
        if verb=="POST" and path==API+"/issue":
            f=b["fields"]
            assert f["project"]=={"key":"ENG"} and f["issuetype"]=={"id":"10001"} and f["summary"]
            if "customfield_10010" in f:assert f["customfield_10010"]=={"id":"4"}
            issues["ENG-9"]={"id":"10009","key":"ENG-9","fields":f}
            return 201,{"id":"10009","key":"ENG-9"}
        if verb=="PUT" and path==I:
            assert set(b)=={"fields"} and b["fields"]
            issues["ENG-7"]["fields"].update(b["fields"])
            return 204,None
        if verb=="PUT" and path==I+"/assignee":
            assert set(b)=={"accountId"}
            issues["ENG-7"]["fields"]["assignee"]=b
            return 204,None
        if verb=="POST" and path==I+"/transitions":
            assert b["transition"]=={"id":"31"}
            issues["ENG-7"]["fields"].update(b.get("fields",{}))
            issues["ENG-7"]["fields"]["status"]={"name":"In Progress (transitioned)"}
            return 204,None
        if (verb=="POST" and path==I+"/comment") or (verb=="PUT" and path==I+"/comment/20"):
            assert b['body']['type']=='doc' and b['body']['version']==1
            cid="21" if verb=="POST" else "20"
            comments[cid]={"id":cid,"body":b["body"],"author":USER}
            return (201 if verb=="POST" else 200),comments[cid]
        if verb=="DELETE" and path==I+"/comment/20":
            del comments["20"]
            return 204,None
        if verb=="DELETE" and path==I:
            assert q=={"deleteSubtasks":"false"}
            del issues["ENG-7"]
            return 204,None
        if verb=="POST" and path==API+"/issueLink":
            assert b["type"]=={"name":"Blocks"} and b["inwardIssue"]["key"] in ("ENG-7","ENG-8")
            links["100"]=b
            return 201,None
        if verb=="DELETE" and path==API+"/issueLink/99":
            del links["99"]
            return 204,None
        if verb=="POST" and path==I+"/worklog":
            assert q=={"adjustEstimate":"leave"} and isinstance(b["timeSpentSeconds"],int)
            worklogs["45"]={"id":"45",**b}
            return 201,worklogs["45"]
        if verb=="POST" and path in (AGILE+"/sprint/11/issue",AGILE+"/backlog/issue"):
            assert b=={"issues":["ENG-7"]}
            membership["ENG-7"]=11 if path.endswith("/11/issue") else None
            return 204,None
        if verb=="POST" and path==AGILE+"/sprint":
            assert b["originBoardId"]==7
            sprints[15]={"id":15,"state":"future",**b}
            return 201,sprints[15]
        if verb=="POST" and path==AGILE+"/sprint/11":
            assert b
            sprints[11].update(b)
            return 200,sprints[11]
        return 404,{"errorMessages":["missing model route"]}

    do_GET=do_POST=do_PUT=do_DELETE=handle_request


if __name__=="__main__":
    from pathlib import Path
    fixtures=Path(__file__).parent
    server=ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT","443"))),Handler)
    tls=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(fixtures/"server.crt",fixtures/"server-key.fixture")
    server.socket=tls.wrap_socket(server.socket,server_side=True)
    server.serve_forever()
