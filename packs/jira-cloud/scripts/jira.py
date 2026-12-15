#!/usr/bin/env python3
"""Jira Cloud REST v3 and Jira Software Cloud. Each operation owns its route and payload."""

import base64
import http.client
import json
import os
import re
import ssl
import sys
from urllib.parse import urlencode


class Failure(Exception):
    pass


def arg(name):
    return os.environ.get("ARG_" + name.upper(), "")


def selected(value, fields):
    return {k: value[k] for k in fields.split() if k in value}


def named(value):
    return selected(value or {}, "id name")


def person(value):
    return selected(value or {}, "accountId displayName active")


def doc(text):
    return {"type": "doc", "version": 1, "content": [
        {"type": "paragraph", "content": ([{"type": "text", "text": line}] if line else [])}
        for line in text.split("\n")
    ]}


def plain(node):
    """Return visible ADF content only; discard hrefs, media URLs and extension attributes."""
    if isinstance(node, str):
        return node
    if not isinstance(node, dict):
        return ""
    if node.get("type") == "text":
        return node.get("text", "")
    if node.get("type") == "hardBreak":
        return "\n"
    if node.get("type") == "mention":
        return node.get("attrs", {}).get("text", "")
    sep = "\n" if node.get("type") in ("doc", "bulletList", "orderedList", "listItem", "table") else ""
    return sep.join(plain(child) for child in node.get("content", []))


def field_value(value):
    if isinstance(value, list):
        return [field_value(row) for row in value]
    if isinstance(value, dict):
        if value.get("type") == "doc":
            return plain(value)
        fields = selected(value, "id name value accountId displayName child")
        return {k: field_value(v) for k, v in fields.items()}
    return value


def field_meta(row):
    result = selected(row, "name required hasDefaultValue operations")
    result["field_id"] = row.get("fieldId") or row.get("key")
    result["schema"] = selected(row.get("schema", {}), "type items custom system")
    if "allowedValues" in row:
        result["allowed_values"] = [field_value(v) for v in row["allowedValues"]]
    return result


def summary(row):
    f = row.get("fields", {})
    return {"id": row["id"], "issue": row["key"], **selected(f, "summary created updated"),
            "status": named(f.get("status")), "type": named(f.get("issuetype")),
            "priority": named(f.get("priority")), "assignee": person(f.get("assignee"))}


def comment(row):
    return {**selected(row, "id created updated"), "author": person(row.get("author")),
            "body": plain(row.get("body")), "visibility": selected(row.get("visibility", {}), "type value")}


def issue_details(row):
    f = row["fields"]
    links = []
    for link in f.get("issuelinks", []):
        links.append({**selected(link, "id"), "type": named(link.get("type")),
                      **{k: link[k]["key"] for k in ("inwardIssue", "outwardIssue") if k in link}})
    return {**summary(row), "description": plain(f.get("description")), "labels": f.get("labels", []),
            "project": named(f.get("project")), "parent": (f.get("parent") or {}).get("key"),
            "reporter": person(f.get("reporter")), "due": f.get("duedate"),
            "fix_versions": [named(v) for v in f.get("fixVersions", [])],
            "components": [named(v) for v in f.get("components", [])],
            "subtasks": [s["key"] for s in f.get("subtasks", [])], "links": links}


def issue_fields():
    fields = {}
    for name in ("summary", "description", "priority", "parent", "due", "labels", "components", "fix_versions"):
        value = arg(name)
        if not value:
            continue
        if name == "description":
            fields[name] = doc(value)
        elif name in ("components", "fix_versions"):
            ids = value.split(",")
            if any(not re.fullmatch(r"[0-9]+", item) for item in ids):
                raise Failure("Version and component selections require comma-separated numeric IDs")
            fields[{"components": "components", "fix_versions": "fixVersions"}[name]] = [{"id": i} for i in ids]
        elif name == "priority":
            fields[name] = {"id": value}
        elif name == "parent":
            fields[name] = {"key" if "-" in value else "id": value}
        elif name == "labels":
            labels = value.split(",")
            if any(not label or re.search(r"\s", label) for label in labels):
                raise Failure("Use comma-separated labels without whitespace")
            fields[name] = labels
        else:
            fields[{"due": "duedate"}.get(name, name)] = value
    if arg("custom_fields"):
        try:
            custom = json.loads(arg("custom_fields"), parse_constant=lambda _: None)
        except (ValueError, RecursionError):
            raise Failure("Custom fields must be a JSON object") from None
        if not isinstance(custom, dict) or len(custom) > 24 or any(not re.fullmatch(r"customfield_[0-9]+", k) for k in custom):
            raise Failure("Only up to 24 customfield_<numeric ID> entries are allowed")
        fields.update(custom)
    if arg("clear"):
        for name in arg("clear").split(","):
            if name not in ("description", "labels", "components", "fixVersions", "duedate", "parent"):
                raise Failure("Unknown field selected to clear")
            if name in fields:
                raise Failure("A field cannot be both set and cleared")
            fields[name] = [] if name in ("labels", "components", "fixVersions") else None
    return fields


BOARD_ERRORS = {
    "backlog": ("Backlogs are not supported on this board", "This board has no backlog. Use board_issues to list its work."),
    "sprint": ("The board does not support sprints", "This board has no sprints. Use boards to find a scrum board."),
}


def board_error(response, feature):
    # Jira normally localizes this text. Only recognized messages map to authored diagnostics.
    raw = response.read(4097)
    if len(raw) <= 4096:
        try:
            errors = json.loads(raw)
        except (ValueError, RecursionError):
            return None
        message, hint = BOARD_ERRORS[feature]
        if isinstance(errors, dict) and errors.get("errorMessages") == [message]:
            return hint
    return None


def request(method, route, params=None, body=None):
    tenant = os.environ.get("JIRA_TENANT", "")
    email, token = os.environ.get("JIRA_EMAIL", ""), os.environ.get("JIRA_API_TOKEN", "")
    if re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.atlassian\.net", tenant):
        host = tenant
    elif re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", tenant):
        host = "api.atlassian.com"
        route = "/ex/jira/" + tenant + route
    else:
        raise Failure("JIRA_TENANT must be an Atlassian Cloud site hostname or cloud ID")
    if not email or not token or ":" in email:
        raise Failure("Configure the runner's Jira account email and API credential")
    params = {k: v for k, v in (params or {}).items() if v != ""}
    path = route + ("?" + urlencode(params) if params else "")
    auth = base64.b64encode((email + ":" + token).encode()).decode()
    headers = {"Authorization": "Basic " + auth, "Accept": "application/json"}
    feature = route.rsplit("/", 1)[-1]
    board_read = method == "GET" and feature in BOARD_ERRORS
    if board_read:
        headers.update({"Accept-Language": "en-US", "X-Force-Accept-Language": "true"})
    encoded = None
    if body is not None:
        encoded = json.dumps(body, allow_nan=False).encode()
        headers["Content-Type"] = "application/json"
    conn = http.client.HTTPSConnection(host, timeout=15, context=ssl.create_default_context())
    try:
        conn.request(method, path, encoded, headers)
        response = conn.getresponse()
        if not 200 <= response.status < 300:
            hint = {400: "check fields, JQL and workflow requirements", 401: "check the site, credential and token type",
                    403: "check granted scopes and project permissions", 404: "resource missing or inaccessible",
                    409: "resource state conflicts with this request", 429: "provider rate limit"}.get(response.status, "request rejected")
            if response.status == 400 and board_read:
                hint = board_error(response, feature) or hint
            raise Failure(f"Jira HTTP {response.status}: {hint}")
        data = response.read(2 * 1024 * 1024 + 1)
        if len(data) > 2 * 1024 * 1024:
            raise Failure("Jira response exceeded 2 MiB; narrow the query or page")
        return json.loads(data) if data.strip() else None
    finally:
        conn.close()


PLATFORM = "/rest/api/3"
AGILE = "/rest/agile/1.0"
SOFTWARE = "/rest/software/1.0"
SUMMARY_FIELDS = "summary,issuetype,status,priority,assignee,updated,created"


def offset_page(response, rows, project=lambda x: x):
    start = int(arg("start_at") or 0)
    limit = int(arg("limit") or 25)
    total = response.get("total")
    count = len(rows)
    more = (start + count < total if total is not None else
            not response["isLast"] if "isLast" in response else count == limit)
    if more and not count:
        raise Failure("Jira returned an empty page with more results")
    return {"items": [project(r) for r in rows], "next_start_at": start + count if more else None, "total": total}


def token_page(response):
    cursor = response.get("nextPageToken")
    if response.get("isLast") is False and not cursor:
        raise Failure("Jira omitted the continuation cursor")
    return {"items": [summary(row) for row in response["issues"]], "next_page_cursor": cursor}


def run(action):
    project, issue = arg("project"), arg("issue")
    project_route = PLATFORM + "/project/" + project
    issue_route = PLATFORM + "/issue/" + issue
    create_meta = PLATFORM + "/issue/createmeta/" + project + "/issuetypes"
    board, sprint = arg("board_id"), arg("sprint_id")
    paging = {"startAt": arg("start_at") or "0", "maxResults": arg("limit") or "25"}
    token_paging = {"maxResults": int(arg("limit") or "25")}
    if arg("page_cursor"):
        token_paging["nextPageToken"] = arg("page_cursor")
    if action == "identity":
        return person(request("GET", PLATFORM + "/myself"))
    if action == "project_details":
        row = request("GET", project_route)
        return {**selected(row, "id name simplified style"), "project_type": row.get("projectTypeKey"), "project": row["key"],
                "lead": person(row.get("lead")), "issue_types": [named(t) for t in row.get("issueTypes", [])]}
    if action == "issue_details":
        fields = SUMMARY_FIELDS + ",description,labels,project,parent,reporter,duedate,fixVersions,components,issuelinks,subtasks"
        return issue_details(request("GET", issue_route, {"fields": fields}))
    if action == "issue_custom_field":
        field = arg("field_id")
        fields = request("GET", issue_route, {"fields": field})["fields"]
        if field not in fields:
            raise Failure("Field missing or inaccessible on this issue")
        return {"field_id": field, "value": field_value(fields[field])}
    if action == "issue_search":
        return token_page(request("POST", PLATFORM + "/search/jql", body={
            **token_paging, "jql": arg("jql"), "fields": SUMMARY_FIELDS.split(",")}))
    if action in ("backlog", "board_issues", "sprint_issues"):
        route = SOFTWARE + ("/sprint/" + sprint + "/issue" if action == "sprint_issues" else
                            "/board/" + board + ("/issue" if action == "board_issues" else "/backlog"))
        return token_page(request("GET", route, {**token_paging, "fields": SUMMARY_FIELDS, "jql": arg("jql")}))
    if action == "link_types":
        return {"items": [selected(v, "id name inward outward") for v in request("GET", PLATFORM + "/issueLinkType")["issueLinkTypes"]]}
    if action == "transitions":
        rows = request("GET", issue_route + "/transitions", {"expand": "transitions.fields"})["transitions"]
        return {"items": [{**selected(r, "id name hasScreen"), "to": named(r.get("to")),
                           "fields": {k: {**field_meta(v), "field_id": k} for k, v in r.get("fields", {}).items()}} for r in rows]}
    if action == "edit_fields":
        rows = request("GET", issue_route + "/editmeta")["fields"]
        return {"items": [{**field_meta(v), "field_id": k} for k, v in rows.items()]}
    if action == "assignable_users":
        rows = request("GET", PLATFORM + "/user/assignable/search",
                       {**paging, "project": project, "query": arg("query")})
        return offset_page({}, rows, person)
    if action in ("projects", "issue_types", "create_fields", "priorities", "resolutions", "components", "versions",
                  "filters", "comments", "changelog", "worklogs", "boards", "sprints"):
        routes = {
            "projects": (PLATFORM + "/project/search", "values", {"query": arg("query")}),
            "issue_types": (create_meta, "issueTypes", {}),
            "create_fields": (create_meta + "/" + arg("type_id"), "fields", {}),
            "priorities": (PLATFORM + "/priority/search", "values", {}),
            "resolutions": (PLATFORM + "/resolution/search", "values", {}),
            "components": (project_route + "/component", "values", {"query": arg("query")}),
            "versions": (project_route + "/version", "values", {"query": arg("query")}),
            "filters": (PLATFORM + "/filter/search", "values", {"filterName": arg("query"), "expand": "jql"}),
            "comments": (issue_route + "/comment", "comments", {}),
            "changelog": (issue_route + "/changelog", "values", {}),
            "worklogs": (issue_route + "/worklog", "worklogs", {}),
            "boards": (AGILE + "/board", "values", {"projectKeyOrId": project, "name": arg("query")}),
            "sprints": (AGILE + "/board/" + board + "/sprint", "values", {"state": arg("state")})}
        route, collection, filters = routes[action]
        data = request("GET", route, {**paging, **filters})
        def project_row(row):
            if action == "projects":
                return {**selected(row, "id name simplified"), "project_type": row.get("projectTypeKey"), "project": row["key"]}
            if action == "create_fields":
                return field_meta(row)
            if action == "comments":
                return comment(row)
            if action == "changelog":
                return {**selected(row, "id created"), "author": person(row.get("author")),
                        "items": [selected(item, "field fieldId fromString toString") for item in row.get("items", [])]}
            if action == "worklogs":
                return {**selected(row, "id started timeSpentSeconds"), "author": person(row.get("author")),
                        "comment": plain(row.get("comment"))}
            return selected(row, "id name type state description subtask released archived releaseDate jql startDate endDate completeDate goal originBoardId")
        # Some tenants return the alternative property name in the v3 create metadata schema.
        rows = data.get(collection)
        if rows is None and action in ("create_fields", "issue_types"):
            rows = data.get("results" if action == "create_fields" else "createMetaIssueType")
        if not isinstance(rows, list):
            raise Failure("Jira returned an unexpected collection")
        return offset_page(data, rows, project_row)
    if action == "board_details":
        row = request("GET", AGILE + "/board/" + board + "/configuration")
        columns = row.get("columnConfig", {}).get("columns", [])
        return {**selected(row, "id name type"), "filter": named(row.get("filter")),
                "columns": [{"name": c["name"], "statuses": [s["id"] for s in c.get("statuses", [])]} for c in columns],
                "ranking_field": row.get("ranking", {}).get("rankCustomFieldId")}
    if action == "sprint_details":
        return selected(request("GET", AGILE + "/sprint/" + sprint), "id name state startDate endDate completeDate originBoardId goal")
    if action == "issue_create":
        fields = issue_fields()
        fields["project"] = {"id" if project.isdigit() else "key": project}
        fields["issuetype"] = {"id": arg("type_id")}
        if arg("account_id"):
            fields["assignee"] = {"accountId": arg("account_id")}
        result = request("POST", PLATFORM + "/issue", body={"fields": fields})
        return {"id": result["id"], "issue": result["key"]}
    if action == "issue_edit":
        fields = issue_fields()
        if not fields:
            raise Failure("At least one field must change")
        request("PUT", issue_route, body={"fields": fields})
    elif action == "issue_assign":
        request("PUT", issue_route + "/assignee", body={"accountId": None if arg("account_id") == "unassigned" else arg("account_id")})
    elif action == "issue_transition":
        body = {"transition": {"id": arg("transition_id")}}
        fields = issue_fields()
        if arg("resolution_id"):
            fields["resolution"] = {"id": arg("resolution_id")}
        if fields:
            body["fields"] = fields
        request("POST", issue_route + "/transitions", body=body)
    elif action in ("comment_add", "comment_edit"):
        route = issue_route + "/comment"
        if action == "comment_edit":
            route += "/" + arg("comment_id")
        return comment(request("POST" if action == "comment_add" else "PUT", route, body={"body": doc(arg("text"))}))
    elif action == "worklog_add":
        body = {"started": arg("started"), "timeSpentSeconds": int(arg("seconds"))}
        if arg("text"):
            body["comment"] = doc(arg("text"))
        result = request("POST", issue_route + "/worklog", {"adjustEstimate": "leave"}, body)
        return selected(result, "id started timeSpentSeconds")
    elif action == "comment_delete":
        request("DELETE", issue_route + "/comment/" + arg("comment_id"))
    elif action == "issue_delete":
        request("DELETE", issue_route, {"deleteSubtasks": "false"})
    elif action == "issue_link":
        request("POST", PLATFORM + "/issueLink", body={"type": {"name": arg("link_type")},
                "inwardIssue": {"key": arg("inward_issue")}, "outwardIssue": {"key": arg("outward_issue")}})
        return {"linked": [arg("inward_issue"), arg("outward_issue")], "type": arg("link_type")}
    elif action == "issue_unlink":
        request("DELETE", PLATFORM + "/issueLink/" + arg("link_id"))
        return {"removed_link": arg("link_id")}
    elif action in ("move_to_sprint", "move_to_backlog"):
        route = "/sprint/" + sprint + "/issue" if action == "move_to_sprint" else "/backlog/issue"
        request("POST", AGILE + route, body={"issues": [issue]})
    elif action in ("sprint_create", "sprint_update"):
        fields = {k: arg(v) for k, v in (("name", "name"), ("goal", "goal"), ("startDate", "start_date"),
                                         ("endDate", "end_date"), ("state", "state")) if arg(v)}
        route = AGILE + "/sprint"
        if action == "sprint_create":
            fields["originBoardId"] = int(board)
        else:
            if not fields:
                raise Failure("At least one sprint field must change")
            route += "/" + sprint
        return selected(request("POST", route, body=fields), "id name goal state startDate endDate originBoardId")
    else:
        raise Failure("Unknown Jira operation")
    return {"accepted": True, "issue": issue}


if __name__ == "__main__":
    try:
        result = json.dumps(run(sys.argv[1]), allow_nan=False, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        if len(result) > 256 * 1024:
            raise Failure("Jira result exceeded 256 KiB; narrow the query or page")
        sys.stdout.buffer.write(result + b"\n")
    except Failure as error:
        sys.exit(str(error))
    except (ValueError, TypeError, KeyError, AttributeError, RecursionError, OSError, http.client.HTTPException):
        sys.exit("Unable to connect to Jira or read the expected response")
