import json

from conftest import ROOT, load_module


def _record(event_name, old_status=None, new_status=None, seq="1"):
    ddb = {
        "Keys": {"userId": {"S": "user-a"}, "todoId": {"S": "t-1"}},
        "SequenceNumber": seq,
        "SizeBytes": 100,
        "StreamViewType": "NEW_AND_OLD_IMAGES",
        "ApproximateCreationDateTime": 1764700000,
    }
    if old_status:
        ddb["OldImage"] = {"userId": {"S": "user-a"}, "todoId": {"S": "t-1"}, "status": {"S": old_status}}
    if new_status:
        ddb["NewImage"] = {"userId": {"S": "user-a"}, "todoId": {"S": "t-1"}, "status": {"S": new_status}}
    return {
        "eventID": seq,
        "eventName": event_name,
        "eventSource": "aws:dynamodb",
        "eventSourceARN": "arn:aws:dynamodb:eu-central-1:123456789012:table/Todos/stream/2026-12-02T00:00:00.000",
        "dynamodb": ddb,
    }


def test_classify():
    mod = load_module("stream_app", ROOT / "backend" / "stream_processor" / "app.py")
    assert mod.classify("INSERT", {}, {"status": "OPEN"}) == "TodosCreated"
    assert mod.classify("REMOVE", {"status": "OPEN"}, {}) == "TodosDeleted"
    assert mod.classify("MODIFY", {"status": "OPEN"}, {"status": "DONE"}) == "TodosCompleted"
    assert mod.classify("MODIFY", {"status": "DONE"}, {"status": "OPEN"}) == "TodosReopened"
    assert mod.classify("MODIFY", {"status": "OPEN"}, {"status": "OPEN"}) == "TodosUpdated"


def test_handler_processes_batch_and_emits_metrics(lambda_context, capsys):
    mod = load_module("stream_app2", ROOT / "backend" / "stream_processor" / "app.py")
    event = {
        "Records": [
            _record("INSERT", new_status="OPEN", seq="1"),
            _record("MODIFY", old_status="OPEN", new_status="DONE", seq="2"),
            _record("REMOVE", old_status="DONE", seq="3"),
        ]
    }
    result = mod.lambda_handler(event, lambda_context)
    assert result == {"batchItemFailures": []}

    out = capsys.readouterr().out
    emf = [json.loads(line) for line in out.splitlines() if '"_aws"' in line]
    assert emf, "expected an Embedded Metric Format log line"
    metric_names = {m["Name"] for d in emf[0]["_aws"]["CloudWatchMetrics"] for m in d["Metrics"]}
    assert {"TodosCreated", "TodosCompleted", "TodosDeleted"} <= metric_names
