"""Disposable work-tracking model behind Linear's pinned public GraphQL schema."""
import json
import ssl
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from uuid import uuid4

from graphql import GraphQLError, build_schema, graphql_sync

SDL = Path("/schema.graphql")
HERE = Path(__file__).parent
NOW = "2026-08-14T12:00:00Z"
CANARY = "packtest-canary-linear-api-65ac"
OAUTH = "packtest-canary-linear-oauth-2957"


def uid(number):
    return f"10000000-0000-4000-8000-{number:012d}"


def row(index, **data):
    return {"id": uid(index), **data}


def initial():
    return {
        "team": [row(1, name="Platform", key="PLAT"), row(16, name="Finance", key="FIN")],
        "user": [row(2, name="Ada", displayName="Ada", active=True)],
        "organization": [row(17, name="Fixture workspace", urlKey="fixture")],
        "state": [row(3, name="In Progress", type="started", position=2, teamId=uid(1))],
        "label": [row(4, name="Incident", color="#ff0000", teamId=uid(1))],
        "status": [row(13, name="Active", type="started", position=2)],
        "issue": [row(5, identifier="PLAT-42", title="Checkout timeouts", description="Replication lag",
                      priority=1, assigneeId=uid(2), stateId=uid(3), projectId=uid(6), projectMilestoneId=uid(7),
                      cycleId=uid(8), teamId=uid(1), labelIds=[uid(4)], estimate=3),
                  row(15, identifier="FIN-2", title="Refunds", priority=3, stateId=uid(3), teamId=uid(16), parentId=uid(5), labelIds=[]),
                  row(18, identifier="PLAT-9", title="Archived checkout error", archivedAt=NOW, priority=2,
                      stateId=uid(3), teamId=uid(1), labelIds=[])],
        "project": [row(6, name="Checkout", description="First phase", content="Error budget", statusId=uid(13),
                        teamIds=[uid(1)], leadId=uid(2), progress=0.4)],
        "milestone": [row(7, name="Canary", description="Initial rollout", projectId=uid(6), status="next")],
        "cycle": [row(8, name="Checkout", number=3, startsAt=NOW, endsAt="2026-08-28T12:00:00Z",
                      isActive=True, progress=0.6, teamId=uid(1))],
        "comment": [row(9, body="Observed packet loss", userId=uid(2), issueId=uid(5))],
        "relation": [row(10, type="blocks", issueId=uid(5), relatedIssueId=uid(15))],
        "update": [row(11, health="onTrack", body="Checkout is stable", projectId=uid(6), userId=uid(2))],
        "document": [row(12, title="Checkout runbook", content="A"*8000+"tail", projectId=uid(6), creatorId=uid(2))],
        "history": [row(14, issueId=uid(5), actorId=uid(2), toStateId=uid(3), fromTitle="Escalation", toTitle="Checkout timeouts")],
    }


STATE = initial()
ROOT = {"issue": "issue", "project": "project", "projectUpdate": "update", "projectMilestone": "milestone",
        "cycle": "cycle", "comment": "comment", "document": "document", "team": "team"}
LISTS = {"teams": "team", "users": "user", "issues": "issue", "issueLabels": "label", "searchIssues": "issue",
         "projects": "project", "projectStatuses": "status", "searchProjects": "project", "searchDocuments": "document"}
NESTED = {
    ("Team", "members"): ("user", None), ("Team", "states"): ("state", "teamId"), ("Team", "projects"): ("project", "teamIds"),
    ("Team", "cycles"): ("cycle", "teamId"), ("Issue", "children"): ("issue", "parentId"), ("Issue", "comments"): ("comment", "issueId"),
    ("Issue", "history"): ("history", "issueId"), ("Issue", "relations"): ("relation", "issueId"),
    ("Issue", "inverseRelations"): ("relation", "relatedIssueId"), ("Project", "projectMilestones"): ("milestone", "projectId"),
    ("Project", "projectUpdates"): ("update", "projectId"), ("Project", "documents"): ("document", "projectId"),
}
LINK = {"team": "team", "project": "project", "cycle": "cycle", "state": "state", "assignee": "user",
        "lead": "user", "user": "user", "creator": "user", "actor": "user", "fromAssignee": "user", "toAssignee": "user",
        "fromState": "state", "toState": "state", "projectMilestone": "milestone", "issue": "issue",
        "relatedIssue": "issue", "status": "status"}
MUTATIONS = {
    "issueCreate": ("issue", "issue"), "issueUpdate": ("issue", "issue"),
    "commentCreate": ("comment", "comment"), "commentUpdate": ("comment", "comment"),
    "projectCreate": ("project", "project"), "projectUpdate": ("project", "project"),
    "projectUpdateCreate": ("update", "projectUpdate"), "projectMilestoneCreate": ("milestone", "projectMilestone"),
    "projectMilestoneUpdate": ("milestone", "projectMilestone"), "cycleCreate": ("cycle", "cycle"),
    "cycleUpdate": ("cycle", "cycle"), "documentCreate": ("document", "document"), "documentUpdate": ("document", "document"),
    "issueRelationCreate": ("relation", "issueRelation"),
}


def get(kind, identifier):
    return next((obj for obj in STATE[kind] if identifier and identifier in (obj["id"], obj.get("identifier"))), None)


def connection(rows, args):
    if "term" in args:
        term = args["term"].lower()
        rows = [r for r in rows if term in (r.get("title") or r.get("name") or "").lower()]
    if args.get("teamId"):
        rows = [r for r in rows if args["teamId"] == r.get("teamId") or args["teamId"] in r.get("teamIds", [])]
    for prop, expr in (args.get("filter") or {}).items():
        if prop == "or":
            rows = [r for r in rows if any(condition["containsIgnoreCase"].lower() in r[key].lower()
                                           for clause in expr for key, condition in clause.items())]
        elif prop == "updatedAt":
            rows = rows if NOW >= expr["gte"] else []
        elif prop == "priority":
            rows = [r for r in rows if r["priority"] == expr["eq"]]
        elif prop == "labels":
            rows = [r for r in rows if expr["id"]["eq"] in r["labelIds"]]
        else:
            rows = [r for r in rows if r.get(prop + "Id") == expr["id"]["eq"]]
    start = int((args.get("after") or "page:0").split(":")[1])
    end = min(len(rows), start + args["first"])
    return {"nodes": rows[start:end], "pageInfo": {"hasNextPage": end < len(rows), "endCursor": "page:"+str(end)}}


def mutate(field, args):
    if field in MUTATIONS:
        kind, result = MUTATIONS[field]
        data = args["input"]
        if field.endswith("Create"):
            obj = {"id": data.get("id", str(uuid4()))}
            if get(kind, obj["id"]):
                raise GraphQLError("Duplicate ID", extensions={"code":"DUPLICATE"})
            if kind == "issue":
                obj["identifier"] = "PLAT-100"
            STATE[kind].append(obj)
        else:
            obj = get(kind, args["id"])
        if obj is None:
            raise GraphQLError("Unknown record")
        obj.update(data)
        return {"success": True, result: obj}
    if field == "issueRelationDelete":
        rel = get("relation", args["id"])
        STATE["relation"].remove(rel)
        return {"success": True, "entityId": args["id"]}
    issue = get("issue", args["id"])
    if field in ("issueArchive", "issueUnarchive"):
        if field == "issueUnarchive" and not issue.get("archivedAt"):
            raise GraphQLError("Issue already active")
        issue["archivedAt"] = NOW if field == "issueArchive" else None
        return {"success": True, "entity": issue}
    if field == "issueAddLabel":
        if args["labelId"] not in issue["labelIds"]:
            issue["labelIds"].append(args["labelId"])
    elif field == "issueRemoveLabel":
        issue["labelIds"].remove(args["labelId"])
    else:
        raise GraphQLError("Unsupported fixture mutation")
    return {"success": True, "issue": issue}


def resolve(obj, info, **args):
    kind, field = info.parent_type.name, info.field_name
    if kind == "Mutation":
        return mutate(field, args)
    if kind == "Query":
        if field == "viewer":
            return STATE["user"][0]
        if field in ROOT:
            found = get(ROOT[field], args["id"])
            if found is None:
                raise GraphQLError("packtest-canary-linear-error-540e", extensions={"code": "NOT_FOUND"})
            return found
        if field in LISTS:
            rows = STATE[LISTS[field]]
            if field in ("issues", "searchIssues") and not args.get("includeArchived"):
                rows = [r for r in rows if not r.get("archivedAt")]
            return connection(rows, args)
    if (kind, field) in NESTED:
        target, ref = NESTED[kind, field]
        return connection([r for r in STATE[target] if ref is None or r.get(ref) == obj["id"]
                           or isinstance(r.get(ref), list) and obj["id"] in r[ref]], args)
    if (kind, field) in (("Issue", "labels"), ("Project", "teams")):
        resource, ref = ("label", "labelIds") if kind == "Issue" else ("team", "teamIds")
        return connection([r for r in STATE[resource] if r["id"] in obj[ref]], args)
    if field in obj:
        return obj[field]
    if field in LINK:
        return get(LINK[field], obj.get(field+"Id"))
    if field == "parent":
        return get({"Issue":"issue","IssueLabel":"label","Comment":"comment"}[kind], obj.get("parentId"))
    if field == "organization":
        return STATE["organization"][0]
    if field in ("updatedAt", "createdAt"):
        return NOW
    if field == "url":
        return "https://linear.app/fixture/" + obj["id"]
    return None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, value):
        raw = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == "/probe":
            return self.reply(200, STATE)
        self.reply(200 if self.path == "/health" else 404, {})

    def do_POST(self):
        if self.path != "/graphql":
            return self.reply(404, {})
        if self.headers.get("Authorization") not in (CANARY, "Bearer "+OAUTH):
            return self.reply(401, {"message":"packtest-canary-linear-error-540e"})
        packet = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        result = graphql_sync(SCHEMA, packet["query"], variable_values=packet["variables"], field_resolver=resolve)
        self.reply(200, result.formatted)


if __name__ == "__main__":
    SCHEMA = build_schema(SDL.read_text())
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(HERE/"server.crt", HERE/"server-key.fixture")
    server = HTTPServer(("", 443), Handler)
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    server.serve_forever()
