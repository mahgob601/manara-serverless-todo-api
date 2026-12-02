"""DynamoDB Streams consumer: audit log + CloudWatch metrics."""

from __future__ import annotations

from typing import Any

from aws_lambda_powertools import Logger, Metrics, Tracer
from aws_lambda_powertools.metrics import MetricUnit
from aws_lambda_powertools.utilities.batch import (
    BatchProcessor,
    EventType,
    process_partial_response,
)
from aws_lambda_powertools.utilities.data_classes.dynamo_db_stream_event import (
    DynamoDBRecord,
)
from aws_lambda_powertools.utilities.typing import LambdaContext

logger = Logger()
tracer = Tracer()
metrics = Metrics()
processor = BatchProcessor(event_type=EventType.DynamoDBStreams)


def classify(event_name: str, old: dict[str, Any], new: dict[str, Any]) -> str | None:
    if event_name == "INSERT":
        return "TodosCreated"
    if event_name == "REMOVE":
        return "TodosDeleted"
    if event_name == "MODIFY":
        before, after = old.get("status"), new.get("status")
        if before != "DONE" and after == "DONE":
            return "TodosCompleted"
        if before == "DONE" and after != "DONE":
            return "TodosReopened"
        return "TodosUpdated"
    return None


@tracer.capture_method
def record_handler(record: DynamoDBRecord) -> None:
    ddb = record.dynamodb
    old = ddb.old_image or {}
    new = ddb.new_image or {}
    keys = ddb.keys or {}
    event_name = record.event_name.name if record.event_name else "UNKNOWN"

    business_event = classify(event_name, old, new)
    logger.info(
        "audit",
        extra={
            "event": business_event,
            "streamEvent": event_name,
            "userId": keys.get("userId"),
            "todoId": keys.get("todoId"),
            "oldStatus": old.get("status"),
            "newStatus": new.get("status"),
            "approximateCreationTime": ddb.approximate_creation_date_time,
        },
    )
    if business_event:
        metrics.add_metric(name=business_event, unit=MetricUnit.Count, value=1)


@logger.inject_lambda_context
@tracer.capture_lambda_handler
@metrics.log_metrics
def lambda_handler(event: dict, context: LambdaContext) -> dict:
    return process_partial_response(
        event=event,
        record_handler=record_handler,
        processor=processor,
        context=context,
    )
