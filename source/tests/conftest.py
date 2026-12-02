import importlib.util
import json
import os
import sys
from pathlib import Path

import boto3
import pytest
from moto import mock_aws

ROOT = Path(__file__).resolve().parents[1]

# must be set before importing the handlers
os.environ.setdefault("AWS_DEFAULT_REGION", "eu-central-1")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "testing")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "testing")
os.environ.setdefault("TABLE_NAME", "Todos")
os.environ.setdefault("STATUS_INDEX_NAME", "StatusIndex")
os.environ.setdefault("POWERTOOLS_SERVICE_NAME", "todo-api")
os.environ.setdefault("POWERTOOLS_METRICS_NAMESPACE", "ServerlessTodo")
os.environ.setdefault("POWERTOOLS_TRACE_DISABLED", "1")


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


class FakeContext:
    function_name = "test"
    memory_limit_in_mb = 128
    invoked_function_arn = "arn:aws:lambda:eu-central-1:123456789012:function:test"
    aws_request_id = "req-1"


@pytest.fixture
def lambda_context():
    return FakeContext()


@pytest.fixture
def ddb_table():
    with mock_aws():
        ddb = boto3.resource("dynamodb")
        table = ddb.create_table(
            TableName="Todos",
            BillingMode="PAY_PER_REQUEST",
            KeySchema=[
                {"AttributeName": "userId", "KeyType": "HASH"},
                {"AttributeName": "todoId", "KeyType": "RANGE"},
            ],
            AttributeDefinitions=[
                {"AttributeName": "userId", "AttributeType": "S"},
                {"AttributeName": "todoId", "AttributeType": "S"},
                {"AttributeName": "statusCreatedAt", "AttributeType": "S"},
            ],
            GlobalSecondaryIndexes=[
                {
                    "IndexName": "StatusIndex",
                    "KeySchema": [
                        {"AttributeName": "userId", "KeyType": "HASH"},
                        {"AttributeName": "statusCreatedAt", "KeyType": "RANGE"},
                    ],
                    "Projection": {"ProjectionType": "ALL"},
                }
            ],
        )
        yield table


@pytest.fixture
def api(ddb_table, lambda_context):
    module = load_module("todo_api_app", ROOT / "backend" / "todo_api" / "app.py")
    module._table = ddb_table

    def call(method, path, body=None, user="user-a", query=None, raw_body=None, headers=None):
        resource = "/todos/{todoId}" if path.count("/") == 2 else "/todos"
        event = {
            "resource": resource,
            "path": path,
            "httpMethod": method,
            "headers": {"Content-Type": "application/json", **(headers or {})},
            "multiValueHeaders": {},
            "queryStringParameters": query,
            "multiValueQueryStringParameters": {k: [v] for k, v in (query or {}).items()} or None,
            "pathParameters": {"todoId": path.split("/")[2]} if resource != "/todos" else None,
            "requestContext": {
                "requestId": "req-1",
                "stage": "api",
                "httpMethod": method,
                "path": f"/api{path}",
                "resourcePath": resource,
                "authorizer": {"claims": {"sub": user, "email": f"{user}@example.com"}} if user else {},
            },
            "body": raw_body if raw_body is not None else (json.dumps(body) if body is not None else None),
            "isBase64Encoded": False,
        }
        resp = module.lambda_handler(event, lambda_context)
        payload = json.loads(resp["body"]) if resp.get("body") else None
        return resp["statusCode"], payload, resp

    return call
