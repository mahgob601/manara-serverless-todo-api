"""To-do CRUD handler behind API Gateway + Cognito authorizer."""

from __future__ import annotations

import base64
import json
import os
import re
import uuid
from datetime import datetime, timezone
from typing import Any

import boto3
from boto3.dynamodb.conditions import Key
from botocore.exceptions import ClientError

from aws_lambda_powertools import Logger, Metrics, Tracer
from aws_lambda_powertools.event_handler import APIGatewayRestResolver, CORSConfig
from aws_lambda_powertools.event_handler.exceptions import (
    BadRequestError,
    NotFoundError,
    UnauthorizedError,
)
from aws_lambda_powertools.logging import correlation_paths
from aws_lambda_powertools.metrics import MetricUnit
from aws_lambda_powertools.utilities.typing import LambdaContext

TABLE_NAME = os.environ.get("TABLE_NAME", "Todos")
STATUS_INDEX = os.environ.get("STATUS_INDEX_NAME", "StatusIndex")
ALLOWED_ORIGIN = os.environ.get("ALLOWED_ORIGIN", "*")

MAX_TITLE = 200
MAX_DESCRIPTION = 2000
DEFAULT_PAGE_SIZE = 50
MAX_PAGE_SIZE = 100

STATUSES = {"OPEN", "DONE"}
PRIORITIES = {"LOW", "MEDIUM", "HIGH"}
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")

logger = Logger()
tracer = Tracer()
metrics = Metrics()

app = APIGatewayRestResolver(
    cors=CORSConfig(allow_origin=ALLOWED_ORIGIN, allow_headers=["Authorization", "Content-Type"], max_age=300)
)

_table = None


def table():
    global _table
    if _table is None:
        _table = boto3.resource("dynamodb").Table(TABLE_NAME)
    return _table


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def current_user_id() -> str:
    ctx = app.current_event.request_context
    claims = (ctx.authorizer.claims or {}) if ctx.authorizer else {}
    sub = claims.get("sub")
    if not sub:
        raise UnauthorizedError("Missing user identity")
    return sub


def json_body() -> dict[str, Any]:
    raw = app.current_event.body
    if not raw:
        return {}
    try:
        body = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise BadRequestError("Request body must be valid JSON") from exc
    if not isinstance(body, dict):
        raise BadRequestError("Request body must be a JSON object")
    return body


def validate_fields(body: dict[str, Any], *, creating: bool) -> dict[str, Any]:
    allowed = {"title", "description", "priority", "dueDate"} | (set() if creating else {"status"})
    unknown = set(body) - allowed
    if unknown:
        raise BadRequestError(f"Unknown field(s): {', '.join(sorted(unknown))}")

    clean: dict[str, Any] = {}

    if "title" in body or creating:
        title = body.get("title")
        if not isinstance(title, str) or not title.strip():
            raise BadRequestError("'title' is required and must be a non-empty string")
        if len(title) > MAX_TITLE:
            raise BadRequestError(f"'title' must be at most {MAX_TITLE} characters")
        clean["title"] = title.strip()

    if "description" in body:
        desc = body["description"]
        if desc is not None and not isinstance(desc, str):
            raise BadRequestError("'description' must be a string")
        if desc and len(desc) > MAX_DESCRIPTION:
            raise BadRequestError(f"'description' must be at most {MAX_DESCRIPTION} characters")
        clean["description"] = (desc or "").strip()

    if "priority" in body:
        prio = str(body["priority"]).upper()
        if prio not in PRIORITIES:
            raise BadRequestError(f"'priority' must be one of {sorted(PRIORITIES)}")
        clean["priority"] = prio

    if "dueDate" in body:
        due = body["dueDate"]
        if due in (None, ""):
            clean["dueDate"] = None
        else:
            if not isinstance(due, str) or not DATE_RE.match(due):
                raise BadRequestError("'dueDate' must be a date in YYYY-MM-DD format")
            try:
                datetime.strptime(due, "%Y-%m-%d")
            except ValueError as exc:
                raise BadRequestError("'dueDate' is not a valid calendar date") from exc
            clean["dueDate"] = due

    if "status" in body:
        status = str(body["status"]).upper()
        if status not in STATUSES:
            raise BadRequestError(f"'status' must be one of {sorted(STATUSES)}")
        clean["status"] = status

    return clean


def to_public(item: dict[str, Any]) -> dict[str, Any]:
    return {k: v for k, v in item.items() if k not in {"userId", "statusCreatedAt"}}


def encode_token(key: dict[str, Any] | None) -> str | None:
    if not key:
        return None
    return base64.urlsafe_b64encode(json.dumps(key).encode()).decode()


def decode_token(token: str, user_id: str) -> dict[str, Any]:
    try:
        key = json.loads(base64.urlsafe_b64decode(token.encode()).decode())
    except Exception as exc:
        raise BadRequestError("Invalid 'nextToken'") from exc
    # token must belong to the caller
    if not isinstance(key, dict) or key.get("userId") != user_id:
        raise BadRequestError("Invalid 'nextToken'")
    return key


@app.get("/todos")
@tracer.capture_method
def list_todos():
    user_id = current_user_id()
    params = app.current_event.query_string_parameters or {}

    try:
        limit = int(params.get("limit", DEFAULT_PAGE_SIZE))
    except ValueError as exc:
        raise BadRequestError("'limit' must be an integer") from exc
    limit = max(1, min(limit, MAX_PAGE_SIZE))

    query: dict[str, Any] = {"Limit": limit}
    status = params.get("status")
    if status:
        status = status.upper()
        if status not in STATUSES:
            raise BadRequestError(f"'status' must be one of {sorted(STATUSES)}")
        query["IndexName"] = STATUS_INDEX
        query["KeyConditionExpression"] = Key("userId").eq(user_id) & Key("statusCreatedAt").begins_with(
            f"{status}#"
        )
    else:
        query["KeyConditionExpression"] = Key("userId").eq(user_id)

    if params.get("nextToken"):
        query["ExclusiveStartKey"] = decode_token(params["nextToken"], user_id)

    resp = table().query(**query)
    items = [to_public(i) for i in resp.get("Items", [])]
    tracer.put_annotation(key="ResultCount", value=len(items))
    return {"items": items, "nextToken": encode_token(resp.get("LastEvaluatedKey"))}


@app.post("/todos")
@tracer.capture_method
def create_todo():
    user_id = current_user_id()
    fields = validate_fields(json_body(), creating=True)

    ts = now_iso()
    item = {
        "userId": user_id,
        "todoId": str(uuid.uuid4()),
        "title": fields["title"],
        "description": fields.get("description", ""),
        "priority": fields.get("priority", "MEDIUM"),
        "status": "OPEN",
        "createdAt": ts,
        "updatedAt": ts,
        "statusCreatedAt": f"OPEN#{ts}",
    }
    if fields.get("dueDate"):
        item["dueDate"] = fields["dueDate"]

    table().put_item(Item=item, ConditionExpression="attribute_not_exists(todoId)")
    metrics.add_metric(name="TodoCreated", unit=MetricUnit.Count, value=1)
    logger.info("todo created", extra={"todoId": item["todoId"]})
    return to_public(item), 201


@app.get("/todos/<todo_id>")
@tracer.capture_method
def get_todo(todo_id: str):
    user_id = current_user_id()
    resp = table().get_item(Key={"userId": user_id, "todoId": todo_id})
    item = resp.get("Item")
    if not item:
        raise NotFoundError("To-do not found")
    return to_public(item)


@app.patch("/todos/<todo_id>")
@tracer.capture_method
def update_todo(todo_id: str):
    user_id = current_user_id()
    fields = validate_fields(json_body(), creating=False)
    if not fields:
        raise BadRequestError("Nothing to update")

    # need createdAt to rebuild the GSI sort key
    existing = table().get_item(Key={"userId": user_id, "todoId": todo_id}).get("Item")
    if not existing:
        raise NotFoundError("To-do not found")

    fields["updatedAt"] = now_iso()
    if "status" in fields:
        fields["statusCreatedAt"] = f"{fields['status']}#{existing['createdAt']}"

    set_parts, remove_parts = [], []
    names: dict[str, str] = {}
    values: dict[str, Any] = {}
    for i, (name, value) in enumerate(fields.items()):
        names[f"#f{i}"] = name
        if value is None:
            remove_parts.append(f"#f{i}")
        else:
            set_parts.append(f"#f{i} = :v{i}")
            values[f":v{i}"] = value

    expr = "SET " + ", ".join(set_parts)
    if remove_parts:
        expr += " REMOVE " + ", ".join(remove_parts)

    try:
        resp = table().update_item(
            Key={"userId": user_id, "todoId": todo_id},
            UpdateExpression=expr,
            ExpressionAttributeNames=names,
            ExpressionAttributeValues=values,
            ConditionExpression="attribute_exists(todoId)",
            ReturnValues="ALL_NEW",
        )
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "ConditionalCheckFailedException":
            raise NotFoundError("To-do not found") from exc
        raise

    if fields.get("status") == "DONE" and existing.get("status") != "DONE":
        metrics.add_metric(name="TodoCompleted", unit=MetricUnit.Count, value=1)
    return to_public(resp["Attributes"])


@app.delete("/todos/<todo_id>")
@tracer.capture_method
def delete_todo(todo_id: str):
    user_id = current_user_id()
    try:
        table().delete_item(
            Key={"userId": user_id, "todoId": todo_id},
            ConditionExpression="attribute_exists(todoId)",
        )
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "ConditionalCheckFailedException":
            raise NotFoundError("To-do not found") from exc
        raise
    return None, 204


@logger.inject_lambda_context(correlation_id_path=correlation_paths.API_GATEWAY_REST)
@tracer.capture_lambda_handler
@metrics.log_metrics
def lambda_handler(event: dict, context: LambdaContext) -> dict:
    return app.resolve(event, context)
