def test_create_and_get(api):
    status, body, _ = api("POST", "/todos", {"title": "  Study for SAA-C03 ", "priority": "high", "dueDate": "2026-12-20"})
    assert status == 201
    assert body["title"] == "Study for SAA-C03"
    assert body["priority"] == "HIGH"
    assert body["status"] == "OPEN"
    assert "userId" not in body and "statusCreatedAt" not in body

    status, fetched, _ = api("GET", f"/todos/{body['todoId']}")
    assert status == 200
    assert fetched == body


def test_validation_errors(api):
    assert api("POST", "/todos", {})[0] == 400
    assert api("POST", "/todos", {"title": "x" * 201})[0] == 400
    assert api("POST", "/todos", {"title": "ok", "priority": "URGENT"})[0] == 400
    assert api("POST", "/todos", {"title": "ok", "dueDate": "2026-02-30"})[0] == 400
    assert api("POST", "/todos", {"title": "ok", "userId": "someone-else"})[0] == 400
    assert api("POST", "/todos", {"title": "ok", "status": "DONE"})[0] == 400


def test_invalid_json(api):
    assert api("POST", "/todos", raw_body="{not json")[0] == 400
    assert api("POST", "/todos", raw_body="[1, 2]")[0] == 400


def test_users_are_isolated(api):
    _, todo, _ = api("POST", "/todos", {"title": "private"}, user="user-a")
    assert api("GET", f"/todos/{todo['todoId']}", user="user-b")[0] == 404
    assert api("PATCH", f"/todos/{todo['todoId']}", {"title": "hacked"}, user="user-b")[0] == 404
    assert api("DELETE", f"/todos/{todo['todoId']}", user="user-b")[0] == 404
    _, listing, _ = api("GET", "/todos", user="user-b")
    assert listing["items"] == []


def test_missing_identity_is_rejected(api):
    assert api("GET", "/todos", user=None)[0] == 401


def test_update_status_moves_item_between_gsi_partitions(api):
    _, a, _ = api("POST", "/todos", {"title": "a"})
    _, b, _ = api("POST", "/todos", {"title": "b"})

    status, updated, _ = api("PATCH", f"/todos/{a['todoId']}", {"status": "done"})
    assert status == 200
    assert updated["status"] == "DONE"
    assert updated["updatedAt"] >= a["updatedAt"]

    _, open_items, _ = api("GET", "/todos", query={"status": "OPEN"})
    _, done_items, _ = api("GET", "/todos", query={"status": "DONE"})
    assert [i["todoId"] for i in open_items["items"]] == [b["todoId"]]
    assert [i["todoId"] for i in done_items["items"]] == [a["todoId"]]


def test_clear_due_date(api):
    _, t, _ = api("POST", "/todos", {"title": "a", "dueDate": "2026-12-31"})
    _, updated, _ = api("PATCH", f"/todos/{t['todoId']}", {"dueDate": None})
    assert "dueDate" not in updated


def test_update_nothing_and_unknown(api):
    _, t, _ = api("POST", "/todos", {"title": "a"})
    assert api("PATCH", f"/todos/{t['todoId']}", {})[0] == 400
    assert api("PATCH", "/todos/does-not-exist", {"title": "x"})[0] == 404


def test_delete(api):
    _, t, _ = api("POST", "/todos", {"title": "a"})
    status, body, _ = api("DELETE", f"/todos/{t['todoId']}")
    assert status == 204 and body is None
    assert api("GET", f"/todos/{t['todoId']}")[0] == 404
    assert api("DELETE", f"/todos/{t['todoId']}")[0] == 404


def test_pagination(api):
    for i in range(5):
        api("POST", "/todos", {"title": f"t{i}"})
    _, page1, _ = api("GET", "/todos", query={"limit": "2"})
    assert len(page1["items"]) == 2 and page1["nextToken"]
    seen = {i["todoId"] for i in page1["items"]}
    token = page1["nextToken"]
    while token:
        _, page, _ = api("GET", "/todos", query={"limit": "2", "nextToken": token})
        seen |= {i["todoId"] for i in page["items"]}
        token = page["nextToken"]
    assert len(seen) == 5


def test_pagination_token_cannot_cross_users(api):
    for i in range(3):
        api("POST", "/todos", {"title": f"t{i}"}, user="user-a")
    _, page, _ = api("GET", "/todos", query={"limit": "1"}, user="user-a")
    status, _, _ = api("GET", "/todos", query={"limit": "1", "nextToken": page["nextToken"]}, user="user-b")
    assert status == 400


def test_bad_query_params(api):
    assert api("GET", "/todos", query={"status": "LATER"})[0] == 400
    assert api("GET", "/todos", query={"limit": "abc"})[0] == 400
    assert api("GET", "/todos", query={"nextToken": "!!!"})[0] == 400


def test_cors_header_present(api):
    _, _, resp = api("GET", "/todos", headers={"Origin": "https://d111111abcdef8.cloudfront.net"})
    headers = {k.lower(): v for k, v in (resp.get("headers") or {}).items()}
    multi = {k.lower(): v for k, v in (resp.get("multiValueHeaders") or {}).items()}
    assert "access-control-allow-origin" in headers or "access-control-allow-origin" in multi
