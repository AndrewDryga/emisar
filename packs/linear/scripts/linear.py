"""Linear GraphQL operations. Only the selections and input fields below reach Linear."""
import datetime
import json
import os
import re
import sys
import urllib.error
import urllib.request


class Failure(Exception):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


PERSON = "id name displayName active"
TEAM = "id name identifier: key"
STATE = "id name type position"
LABEL = "id name color team { id name } parent { id name }"
ISSUE = "id identifier title url priority updatedAt archivedAt state { id name type } assignee { id displayName }"
ISSUE_DETAIL = ISSUE + """ description createdAt dueDate estimate team { id name }
  project { id name } projectMilestone { id name } cycle { id number name }
  parent { id identifier title }"""
PROJECT = "id name url progress status { id name type } lead { id displayName } startDate targetDate"
MILESTONE = "id name targetDate status project { id name }"
CYCLE = "id number name startsAt endsAt isActive progress team { id name }"
COMMENT = "id body createdAt updatedAt url user { id displayName } parent { id }"
UPDATE = "id body createdAt health url user { id displayName }"
RELATION = "id type issue { id identifier title } relatedIssue { id identifier title }"
DOCUMENT = "id title url updatedAt project { id name }"
HISTORY = """id createdAt actor { id displayName } fromState { id name } toState { id name }
             fromAssignee { id displayName } toAssignee { id displayName }
             fromTitle toTitle fromPriority toPriority"""


def arg(name):
    return os.environ.get("ARG_" + name.upper(), "")


# Each connection has at most one parent and one cursor. Issue relations are directed.
PAGES = {
    "list_teams": ("teams", TEAM),
    "list_users": ("users", PERSON),
    "list_team_members": ("team.members", PERSON),
    "list_workflow_states": ("team.states", STATE),
    "list_labels": ("issueLabels", LABEL),
    "list_issue_labels": ("issue.labels", LABEL),
    "list_issues": ("issues", ISSUE),
    "search_issues": ("searchIssues", ISSUE),
    "list_subissues": ("issue.children", ISSUE),
    "list_comments": ("issue.comments", COMMENT),
    "list_issue_history": ("issue.history", HISTORY),
    "list_issue_relations": ("issue.relations", RELATION),
    "list_incoming_relations": ("issue.inverseRelations", RELATION),
    "list_projects": ("projects", PROJECT),
    "search_projects": ("searchProjects", "id name url progress status { id name type }"),
    "list_project_statuses": ("projectStatuses", STATE),
    "list_project_teams": ("project.teams", TEAM),
    "list_project_milestones": ("project.projectMilestones", MILESTONE),
    "list_project_updates": ("project.projectUpdates", UPDATE),
    "list_cycles": ("team.cycles", CYCLE),
    "list_project_documents": ("project.documents", DOCUMENT),
    "search_documents": ("searchDocuments", DOCUMENT),
}

DETAILS = {
    "workspace": ("viewer", PERSON + " organization { id name slug: urlKey }"),
    "get_issue": ("issue", ISSUE_DETAIL),
    "get_comment": ("comment", COMMENT),
    "get_project": ("project", PROJECT + " description content"),
    "get_project_update": ("projectUpdate", UPDATE),
    "get_milestone": ("projectMilestone", MILESTONE + " description"),
    "get_cycle": ("cycle", CYCLE + " description"),
    "get_document": ("document", DOCUMENT + " content creator { id displayName } issue { id identifier }"),
}


# Only the fields listed here may enter an input. Empty optionals are omitted on edits.
# A client-specified creation UUID allows reconciliation by ID after an ambiguous response.
ISSUE_FIELDS = "title description state_id assignee_id priority estimate due_date project_id milestone_id cycle_id parent_id"
PROJECT_FIELDS = "name description lead_id status_id start_date target_date"
CHANGES = {
    "create_issue": ("issueCreate", "IssueCreateInput", "issue", "team_id " + ISSUE_FIELDS + " creation_id"),
    "update_issue": ("issueUpdate", "IssueUpdateInput", "issue", ISSUE_FIELDS),
    "create_comment": ("commentCreate", "CommentCreateInput", "comment", "issue_id body parent_id creation_id"),
    "update_comment": ("commentUpdate", "CommentUpdateInput", "comment", "body"),
    "create_relation": ("issueRelationCreate", "IssueRelationCreateInput", "issueRelation", "issue_id related_issue_id type creation_id"),
    "create_project": ("projectCreate", "ProjectCreateInput", "project", "team_id " + PROJECT_FIELDS + " creation_id"),
    "update_project": ("projectUpdate", "ProjectUpdateInput", "project", PROJECT_FIELDS),
    "post_project_update": ("projectUpdateCreate", "ProjectUpdateCreateInput", "projectUpdate", "project_id body health creation_id"),
    "create_milestone": ("projectMilestoneCreate", "ProjectMilestoneCreateInput", "projectMilestone", "project_id name description target_date creation_id"),
    "update_milestone": ("projectMilestoneUpdate", "ProjectMilestoneUpdateInput", "projectMilestone", "name description target_date"),
    "create_cycle": ("cycleCreate", "CycleCreateInput", "cycle", "team_id name description starts_at ends_at creation_id"),
    "update_cycle": ("cycleUpdate", "CycleUpdateInput", "cycle", "name description starts_at ends_at"),
    "create_document": ("documentCreate", "DocumentCreateInput", "document", "project_id title content creation_id"),
    "update_document": ("documentUpdate", "DocumentUpdateInput", "document", "title content"),
}

DIRECT = {
    "archive_issue": ("issueArchive", "entity"),
    "unarchive_issue": ("issueUnarchive", "entity"),
    "add_issue_label": ("issueAddLabel", "issue"),
    "remove_issue_label": ("issueRemoveLabel", "issue"),
    "remove_relation": ("issueRelationDelete", None),
}


def api_name(name):
    if name == "creation_id":
        return "id"
    if name == "milestone_id":
        return "projectMilestoneId"
    first, *other = name.split("_")
    return first + "".join(part.title() for part in other)


def request(query, variables):
    key = os.getenv("LINEAR_API_KEY", "")
    oauth = os.getenv("LINEAR_OAUTH_TOKEN", "")
    if bool(key) == bool(oauth) or not re.fullmatch(r"[A-Za-z0-9_.~+/=-]{1,4096}", key or oauth):
        raise Failure("Configure exactly one valid Linear API key or OAuth access token")
    url = "https://api.linear.app/graphql"
    body = json.dumps({"query": query, "variables": variables}).encode()
    req = urllib.request.Request(url, body, {"Authorization": key or "Bearer " + oauth, "Content-Type": "application/json"})
    opener = urllib.request.build_opener(NoRedirect())
    try:
        with opener.open(req, timeout=20) as response:
            raw = response.read(4 * 1024 * 1024 + 1)
    except urllib.error.HTTPError as exc:
        raise Failure(f"Linear HTTP {exc.code}. Check access, rate limits and the affected record before retrying.") from None
    except OSError:
        raise Failure("Linear transport failed. Reconcile attempted writes before retrying.") from None
    if len(raw) > 4 * 1024 * 1024:
        raise Failure("Linear response exceeded 4 MiB. Narrow the selection or reduce the page size.")
    data = json.loads(raw)
    if data.get("errors"):
        codes = [err.get("extensions", {}).get("code", "") for err in data["errors"] if isinstance(err, dict)]
        safe = sorted({c for c in codes if isinstance(c, str) and re.fullmatch(r"[A-Za-z0-9_]{1,64}", c)})
        raise Failure("Linear GraphQL request failed" + (" (" + ", ".join(safe) + ")" if safe else "") + ". Check permissions, identifiers and current state before retrying.")
    if not isinstance(data.get("data"), dict):
        raise Failure("Linear response lacked data. Reconcile attempted writes before retrying.")
    return data["data"]


def selected(value, text_offset=0, text_limit=192):
    """Expose bounded text, with offsets into full bodies and no change to identifiers."""
    if not isinstance(value, dict):
        raise Failure("Unexpected Linear record")
    result = {}
    for field, item in value.items():
        if isinstance(item, dict):
            result[field] = selected(item)
        elif field in ("description", "body", "content") and isinstance(item, str):
            end = text_offset + text_limit
            result[field] = item[text_offset:end]
            result[field + "_next_offset"] = end if len(item) > end else None
        elif isinstance(item, str) and len(item) > 512:
            result[field] = item[:511] + "…"
        else:
            result[field] = item
    return result


def issue_filter():
    result = {}
    for field, name in (("team", "team_id"), ("state", "state_id"), ("assignee", "assignee_id"),
                        ("project", "project_id"), ("cycle", "cycle_id"), ("labels", "label_id"),
                        ("projectMilestone", "milestone_id")):
        if arg(name):
            result[field] = {"id": {"eq": arg(name)}}
    if arg("filter_priority"):
        result["priority"] = {"eq": int(arg("filter_priority"))}
    if arg("updated_since"):
        result["updatedAt"] = {"gte": arg("updated_since")}
    return result


def page(action):
    path, fields = PAGES[action]
    variables = {"first": int(arg("limit")), "after": arg("page_cursor") or None}
    declarations = ["$first:Int!", "$after:String"]
    parameters = ["first:$first", "after:$after"]
    if action.startswith("search_"):
        variables["term"] = arg("term")
        declarations.append("$term:String!")
        parameters.append("term:$term")
    if action in ("list_issues", "search_issues"):
        variables["archived"] = arg("include_archived").lower() == "true"
        declarations.append("$archived:Boolean!")
        parameters.append("includeArchived:$archived")
        variables["filter"] = issue_filter()
        declarations.append("$filter:IssueFilter!")
        parameters.append("filter:$filter")
    if action in ("search_projects", "search_documents") and arg("team_id"):
        variables["teamId"] = arg("team_id")
        declarations.append("$teamId:String!")
        parameters.append("teamId:$teamId")
    if action == "list_projects" and arg("team_id"):
        path = "team.projects"
    if action == "list_users" and arg("name"):
        variables["filter"] = {"or": [{"name": {"containsIgnoreCase": arg("name")}}, {"displayName": {"containsIgnoreCase": arg("name")}}]}
        declarations.append("$filter:UserFilter!")
        parameters.append("filter:$filter")
    parts = path.split(".")
    if len(parts) == 2:
        parent = parts[0]
        declarations.append("$id:String!")
        variables["id"] = arg(parent + "_id")
    field = parts[-1] + "(" + ", ".join(parameters) + ")"
    selection = field + "{ nodes { " + fields + " } pageInfo { hasNextPage endCursor } }"
    if len(parts) == 2:
        selection = parent + "(id:$id){ " + selection + " }"
    operation = "query(" + ", ".join(declarations) + "){ " + selection + " }"
    connection = request(operation, variables)
    for part in parts:
        connection = connection[part]
    info = connection["pageInfo"]
    more = info["hasNextPage"]
    cursor = info["endCursor"] if more else None
    if not isinstance(more, bool) or more and (not isinstance(cursor, str) or not 1 <= len(cursor) <= 2048):
        raise Failure("Invalid continuation from Linear")
    rows = connection["nodes"]
    if not isinstance(rows, list) or len(rows) > variables["first"]:
        raise Failure("Unexpected Linear page size")
    return {"results": [selected(row) for row in rows], "pagination": {"has_more": more, "next_page_cursor": cursor}}


def detail(action):
    root, fields = DETAILS[action]
    if action == "workspace":
        obj = request("query { viewer { " + fields + " } }", {})["viewer"]
    else:
        q = "query($id:String!){ " + root + "(id:$id){ " + fields + " } }"
        obj = request(q, {"id": arg("id")})[root]
    return {"result": selected(obj, int(arg("text_offset") or 0), 8000)}


def change(action):
    if action in DIRECT:
        root, entity = DIRECT[action]
        params = ["id:$id"]
        declarations = ["$id:String!"]
        variables = {"id": arg("id")}
        if action in ("add_issue_label", "remove_issue_label"):
            declarations.append("$label:String!")
            params.append("labelId:$label")
            variables["label"] = arg("label_id")
        selection = entity + " { id }" if entity else "entityId"
    else:
        root, input_type, entity, names = CHANGES[action]
        values = {}
        for name in names.split():
            value = arg(name)
            if not value:
                continue
            if name in ("start_date", "target_date", "due_date"):
                datetime.date.fromisoformat(value)
            if name in ("starts_at", "ends_at"):
                datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
            if action == "create_project" and name == "team_id":
                values["teamIds"] = [value]
            else:
                values[api_name(name)] = int(value) if name in ("estimate", "priority") else value
        clear = arg("clear_field") if action == "update_issue" else ""
        if clear:
            field = api_name(clear)
            if field in values:
                raise Failure("Cannot set and clear the same field")
            values[field] = None
        if not values:
            raise Failure("Provide at least one change")
        if "startsAt" in values and "endsAt" in values and values["startsAt"] >= values["endsAt"]:
            raise Failure("Cycle end must follow its start")
        declarations, params = ["$input:" + input_type + "!"], ["input:$input"]
        variables = {"input": values}
        if action.startswith("update_"):
            declarations.append("$id:String!")
            params.append("id:$id")
            variables["id"] = arg("id")
        receipt = {"issue": "id identifier url", "comment": "id url", "document": "id url",
                   "project": "id name url", "projectUpdate": "id url"}.get(entity, "id")
        selection = entity + " { " + receipt + " }"
    query = "mutation(" + ", ".join(declarations) + "){ " + root + "(" + ", ".join(params) + "){ success " + selection + " } }"
    result = request(query, variables)[root]
    if result["success"] is not True:
        raise Failure("Linear did not confirm success. Inspect the record before retrying.")
    record = result[entity] if entity else {"id": result["entityId"]}
    if not isinstance(record, dict) or not record.get("id"):
        raise Failure("Linear confirmed the write without a record ID. Inspect the record before retrying.")
    return {"result": selected(record)}


def main(action):
    if action in PAGES:
        return page(action)
    if action in DETAILS:
        return detail(action)
    if action in CHANGES or action in DIRECT:
        return change(action)
    raise Failure("Unknown Linear operation")


if __name__ == "__main__":
    try:
        encoded = json.dumps(main(sys.argv[1]), ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode()
        if len(encoded) > 262144:
            raise Failure("Result exceeds the output limit. Use a smaller page or a detail action.")
        sys.stdout.buffer.write(encoded + b"\n")
    except Failure as error:
        sys.exit(str(error))
    except (KeyError, TypeError, ValueError, AttributeError, RecursionError):
        sys.exit("Invalid Linear input or response. Reconcile attempted writes before retrying.")
