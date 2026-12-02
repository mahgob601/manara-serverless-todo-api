#!/usr/bin/env bash
# Deletes everything deploy.sh created (ids from ~/todo-deploy.env).
set -uo pipefail
STATE="${STATE_FILE:-$HOME/todo-deploy.env}"
[[ -f $STATE ]] || { echo "No state file at $STATE - nothing to delete."; exit 0; }
# shellcheck disable=SC1090
source "$STATE"
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""

step() { printf '\n\033[1;33m==> %s\033[0m\n' "$*"; }
try() { "$@" >/dev/null 2>&1 && echo "    deleted" || echo "    (skipped: not found or already gone)"; }

read -r -p "Delete the Serverless To-Do stack in account $ACCOUNT_ID ($REGION)? Type 'delete' to continue: " answer
[[ $answer == delete ]] || { echo "Aborted."; exit 1; }

step "CloudFront distribution ${DISTRIBUTION_ID:-}"
if [[ -n ${DISTRIBUTION_ID:-} ]] && aws cloudfront get-distribution --id "$DISTRIBUTION_ID" >/dev/null 2>&1; then
  ETAG=$(aws cloudfront get-distribution-config --id "$DISTRIBUTION_ID" --query ETag --output text)
  aws cloudfront get-distribution-config --id "$DISTRIBUTION_ID" --query DistributionConfig --output json \
    | jq '.Enabled=false | .WebACLId=""' > /tmp/cf-disable.json
  aws cloudfront update-distribution --id "$DISTRIBUTION_ID" --if-match "$ETAG" \
    --distribution-config file:///tmp/cf-disable.json >/dev/null
  rm -f /tmp/cf-disable.json
  echo "    disabled; waiting for deployment..."
  aws cloudfront wait distribution-deployed --id "$DISTRIBUTION_ID"
  ETAG=$(aws cloudfront get-distribution --id "$DISTRIBUTION_ID" --query ETag --output text)
  try aws cloudfront delete-distribution --id "$DISTRIBUTION_ID" --if-match "$ETAG"
fi
if [[ -n ${OAC_ID:-} ]]; then
  ETAG=$(aws cloudfront get-origin-access-control --id "$OAC_ID" --query ETag --output text 2>/dev/null)
  [[ -n $ETAG ]] && try aws cloudfront delete-origin-access-control --id "$OAC_ID" --if-match "$ETAG"
fi

step "WAF web ACL"
if [[ -n ${WAF_ID:-} ]]; then
  LOCK=$(aws wafv2 get-web-acl --region us-east-1 --scope CLOUDFRONT --name todo-web-acl --id "$WAF_ID" --query LockToken --output text 2>/dev/null)
  [[ -n $LOCK ]] && try aws wafv2 delete-web-acl --region us-east-1 --scope CLOUDFRONT --name todo-web-acl --id "$WAF_ID" --lock-token "$LOCK"
fi
try aws cloudwatch delete-alarms --region us-east-1 --alarm-names todo-waf-blocked

step "S3 bucket ${BUCKET:-}"
if [[ -n ${BUCKET:-} ]]; then
  aws s3 rm "s3://$BUCKET" --recursive >/dev/null 2>&1
  try aws s3api delete-bucket --bucket "$BUCKET"
fi

step "API Gateway (usage plan, API key, API + cache)"
if [[ -n ${USAGE_PLAN_ID:-} ]]; then
  aws apigateway update-usage-plan --usage-plan-id "$USAGE_PLAN_ID" \
    --patch-operations "op=remove,path=/apiStages,value=$API_ID:api" >/dev/null 2>&1
  try aws apigateway delete-usage-plan --usage-plan-id "$USAGE_PLAN_ID"
fi
[[ -n ${API_KEY_ID:-} ]] && try aws apigateway delete-api-key --api-key "$API_KEY_ID"
[[ -n ${API_ID:-} ]] && try aws apigateway delete-rest-api --rest-api-id "$API_ID"

step "Lambda functions and stream trigger"
[[ -n ${ESM_UUID:-} ]] && try aws lambda delete-event-source-mapping --uuid "$ESM_UUID"
try aws lambda delete-function --function-name TodoStreamProcessor
try aws lambda delete-function --function-name TodoApi

step "DynamoDB table Todos"
try aws dynamodb delete-table --table-name Todos

step "Cognito user pool"
if [[ -n ${USER_POOL_ID:-} ]]; then
  [[ -n ${COGNITO_DOMAIN_PREFIX:-} ]] && try aws cognito-idp delete-user-pool-domain --user-pool-id "$USER_POOL_ID" --domain "$COGNITO_DOMAIN_PREFIX"
  try aws cognito-idp delete-user-pool --user-pool-id "$USER_POOL_ID"
fi

step "IAM roles"
for role in TodoApiRole TodoStreamProcessorRole; do
  for p in $(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
    aws iam detach-role-policy --role-name "$role" --policy-arn "$p"
  done
  aws iam delete-role-policy --role-name "$role" --policy-name TodoTableCrud >/dev/null 2>&1
  try aws iam delete-role --role-name "$role"
done

step "CloudWatch alarms, SNS topic, log groups"
try aws cloudwatch delete-alarms --alarm-names todo-api-lambda-errors todo-api-5xx
[[ -n ${ALARM_TOPIC_ARN:-} ]] && try aws sns delete-topic --topic-arn "$ALARM_TOPIC_ARN"
for lg in /aws/lambda/TodoApi /aws/lambda/TodoStreamProcessor; do
  try aws logs delete-log-group --log-group-name "$lg"
done

mv "$STATE" "$STATE.deleted-$(date +%Y%m%d%H%M%S)"
echo
echo "Done. State file archived next to $STATE."
