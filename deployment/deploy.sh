#!/usr/bin/env bash
# Deploys the stack with the AWS CLI. Run from CloudShell:
#   AWS_REGION=eu-central-1 ./deployment/deploy.sh
# Resource ids are saved to ~/todo-deploy.env; re-running skips finished steps.
set -euo pipefail

REGION="${AWS_REGION:-eu-central-1}"
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""
STATE="${STATE_FILE:-$HOME/todo-deploy.env}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TABLE=Todos
INDEX=StatusIndex
STAGE=api
NAMESPACE=ServerlessTodo

touch "$STATE"
# shellcheck disable=SC1090
source "$STATE"

save() {
  local k=$1 v=$2
  grep -v "^$k=" "$STATE" > "$STATE.tmp" || true
  mv "$STATE.tmp" "$STATE"
  printf '%s=%q\n' "$k" "$v" >> "$STATE"
  printf -v "$k" '%s' "$v"
}
setv() {
  local k=$1 v; shift
  v=$("$@") || { echo "FAILED: $*" >&2; exit 1; }
  save "$k" "$v"
}
step() { printf '\n\033[1;33m==> %s\033[0m\n' "$*"; }
done_() { printf '    \033[32mok\033[0m %s\n' "$*"; }

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
save ACCOUNT_ID "$ACCOUNT_ID"
save REGION "$REGION"
echo "Account $ACCOUNT_ID, region $REGION, state file $STATE"

step "1. DynamoDB table $TABLE (on-demand, GSI $INDEX, stream NEW_AND_OLD_IMAGES)"
if ! aws dynamodb describe-table --table-name "$TABLE" >/dev/null 2>&1; then
  aws dynamodb create-table --table-name "$TABLE" \
    --billing-mode PAY_PER_REQUEST \
    --attribute-definitions AttributeName=userId,AttributeType=S AttributeName=todoId,AttributeType=S AttributeName=statusCreatedAt,AttributeType=S \
    --key-schema AttributeName=userId,KeyType=HASH AttributeName=todoId,KeyType=RANGE \
    --global-secondary-indexes "IndexName=$INDEX,KeySchema=[{AttributeName=userId,KeyType=HASH},{AttributeName=statusCreatedAt,KeyType=RANGE}],Projection={ProjectionType=ALL}" \
    --stream-specification StreamEnabled=true,StreamViewType=NEW_AND_OLD_IMAGES >/dev/null
  aws dynamodb wait table-exists --table-name "$TABLE"
fi
setv TABLE_ARN aws dynamodb describe-table --table-name "$TABLE" --query Table.TableArn --output text
setv STREAM_ARN aws dynamodb describe-table --table-name "$TABLE" --query Table.LatestStreamArn --output text
done_ "$TABLE_ARN"

step "2. IAM roles (least privilege)"
TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
create_role() { # name policy-arn...
  local name=$1; shift
  if ! aws iam get-role --role-name "$name" >/dev/null 2>&1; then
    aws iam create-role --role-name "$name" --assume-role-policy-document "$TRUST" >/dev/null
    NEW_ROLE=1
  fi
  for p in "$@"; do aws iam attach-role-policy --role-name "$name" --policy-arn "$p"; done
}
NEW_ROLE=0
create_role TodoApiRole \
  arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole \
  arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess
sed -e "s/REGION/$REGION/g" -e "s/ACCOUNT_ID/$ACCOUNT_ID/g" "$ROOT/deployment/todo-api-policy.json" > /tmp/todo-policy.json
aws iam put-role-policy --role-name TodoApiRole --policy-name TodoTableCrud --policy-document file:///tmp/todo-policy.json
create_role TodoStreamProcessorRole \
  arn:aws:iam::aws:policy/service-role/AWSLambdaDynamoDBExecutionRole \
  arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess
setv API_ROLE_ARN aws iam get-role --role-name TodoApiRole --query Role.Arn --output text
setv STREAM_ROLE_ARN aws iam get-role --role-name TodoStreamProcessorRole --query Role.Arn --output text
if [[ $NEW_ROLE == 1 ]]; then echo "    waiting 15s for IAM propagation"; sleep 15; fi
done_ "TodoApiRole, TodoStreamProcessorRole"

step "3. Lambda functions (Python 3.13 + Powertools layer, X-Ray active tracing)"
"$ROOT/deployment/build-lambda-packages.sh" >/dev/null
DIST="$ROOT/deployment/dist"

if [[ -z ${POWERTOOLS_LAYER_ARN:-} ]]; then
  POWERTOOLS_LAYER_ARN=$(aws ssm get-parameter --name /aws/service/powertools/python/x86_64/python3.13/latest \
    --query Parameter.Value --output text 2>/dev/null || true)
fi
if [[ -z ${POWERTOOLS_LAYER_ARN:-} || $POWERTOOLS_LAYER_ARN == None ]]; then
  POWERTOOLS_LAYER_ARN=$(aws ssm get-parameters-by-path --path /aws/service/powertools/python/x86_64/python3.13 \
    --query 'Parameters[].Value' --output text 2>/dev/null | tr '\t' '\n' | sort -t: -k8 -n | tail -1 || true)
fi
[[ -n ${POWERTOOLS_LAYER_ARN:-} ]] || { echo "Could not resolve the Powertools layer ARN; set POWERTOOLS_LAYER_ARN"; exit 1; }
save POWERTOOLS_LAYER_ARN "$POWERTOOLS_LAYER_ARN"
echo "    Powertools layer: $POWERTOOLS_LAYER_ARN"

deploy_fn() { # name role zip env-json
  local name=$1 role=$2 zip=$3 env=$4
  if aws lambda get-function --function-name "$name" >/dev/null 2>&1; then
    aws lambda update-function-code --function-name "$name" --zip-file "fileb://$zip" >/dev/null
    aws lambda wait function-updated-v2 --function-name "$name"
  else
    aws lambda create-function --function-name "$name" --runtime python3.13 --architectures x86_64 \
      --role "$role" --handler app.lambda_handler --zip-file "fileb://$zip" \
      --memory-size 256 --timeout 10 --tracing-config Mode=Active \
      --layers "$POWERTOOLS_LAYER_ARN" --environment "$env" >/dev/null
    aws lambda wait function-active-v2 --function-name "$name"
  fi
}
API_ENV='{"Variables":{"TABLE_NAME":"'$TABLE'","STATUS_INDEX_NAME":"'$INDEX'","ALLOWED_ORIGIN":"*","POWERTOOLS_SERVICE_NAME":"todo-api","POWERTOOLS_METRICS_NAMESPACE":"'$NAMESPACE'","POWERTOOLS_LOG_LEVEL":"INFO"}}'
STREAM_ENV='{"Variables":{"POWERTOOLS_SERVICE_NAME":"todo-stream","POWERTOOLS_METRICS_NAMESPACE":"'$NAMESPACE'","POWERTOOLS_LOG_LEVEL":"INFO"}}'
deploy_fn TodoApi "$API_ROLE_ARN" "$DIST/todo_api.zip" "$API_ENV"
deploy_fn TodoStreamProcessor "$STREAM_ROLE_ARN" "$DIST/stream_processor.zip" "$STREAM_ENV"
setv API_FN_ARN aws lambda get-function --function-name TodoApi --query Configuration.FunctionArn --output text
done_ "TodoApi, TodoStreamProcessor"

step "4. DynamoDB Streams trigger -> TodoStreamProcessor"
if [[ -z ${ESM_UUID:-} ]]; then
  ESM=$(aws lambda create-event-source-mapping --function-name TodoStreamProcessor \
    --event-source-arn "$STREAM_ARN" --starting-position LATEST --batch-size 100 \
    --maximum-retry-attempts 3 --function-response-types ReportBatchItemFailures \
    --query UUID --output text)
  save ESM_UUID "$ESM"
fi
done_ "mapping $ESM_UUID"

step "5. Cognito user pool, SPA app client, hosted login domain"
if [[ -z ${USER_POOL_ID:-} ]]; then
  setv USER_POOL_ID aws cognito-idp create-user-pool --pool-name todo-users \
    --username-attributes email --auto-verified-attributes email \
    --policies 'PasswordPolicy={MinimumLength=8,RequireUppercase=true,RequireLowercase=true,RequireNumbers=true,RequireSymbols=false}' \
    --account-recovery-setting 'RecoveryMechanisms=[{Priority=1,Name=verified_email}]' \
    --query UserPool.Id --output text
fi
save USER_POOL_ARN "arn:aws:cognito-idp:$REGION:$ACCOUNT_ID:userpool/$USER_POOL_ID"
client_args=(--user-pool-id "$USER_POOL_ID" --client-name todo-web
  --explicit-auth-flows ALLOW_REFRESH_TOKEN_AUTH ALLOW_USER_SRP_AUTH
  --supported-identity-providers COGNITO
  --allowed-o-auth-flows code --allowed-o-auth-scopes openid email --allowed-o-auth-flows-user-pool-client
  --prevent-user-existence-errors ENABLED)
if [[ -z ${CLIENT_ID:-} ]]; then
  # real callback URL is set after CloudFront is created
  setv CLIENT_ID aws cognito-idp create-user-pool-client "${client_args[@]}" --no-generate-secret \
    --callback-urls '["https://example.com/"]' --logout-urls '["https://example.com/"]' \
    --query UserPoolClient.ClientId --output text
fi
if [[ -z ${COGNITO_DOMAIN_PREFIX:-} ]]; then
  prefix="todo-${ACCOUNT_ID}"
  aws cognito-idp create-user-pool-domain --user-pool-id "$USER_POOL_ID" --domain "$prefix" --managed-login-version 1 >/dev/null
  save COGNITO_DOMAIN_PREFIX "$prefix"
fi
save COGNITO_DOMAIN "https://$COGNITO_DOMAIN_PREFIX.auth.$REGION.amazoncognito.com"
done_ "pool $USER_POOL_ID, client $CLIENT_ID, $COGNITO_DOMAIN"

step "6. API Gateway REST API (Cognito authorizer, API key, cache keys, stage '$STAGE')"
if [[ -z ${API_ID:-} ]]; then
  setv API_ID aws apigateway create-rest-api --name todo-api --endpoint-configuration types=REGIONAL --query id --output text
fi
ROOT_ID=$(aws apigateway get-resources --rest-api-id "$API_ID" --query "items[?path=='/'].id" --output text)
res_id() { aws apigateway get-resources --rest-api-id "$API_ID" --query "items[?path=='$1'].id" --output text; }
TODOS_ID=$(res_id /todos)
[[ -n $TODOS_ID ]] || TODOS_ID=$(aws apigateway create-resource --rest-api-id "$API_ID" --parent-id "$ROOT_ID" --path-part todos --query id --output text)
ITEM_ID=$(res_id '/todos/{todoId}')
[[ -n $ITEM_ID ]] || ITEM_ID=$(aws apigateway create-resource --rest-api-id "$API_ID" --parent-id "$TODOS_ID" --path-part '{todoId}' --query id --output text)

if [[ -z ${AUTHORIZER_ID:-} ]]; then
  setv AUTHORIZER_ID aws apigateway create-authorizer --rest-api-id "$API_ID" --name cognito \
    --type COGNITO_USER_POOLS --provider-arns "$USER_POOL_ARN" \
    --identity-source method.request.header.Authorization --query id --output text
fi

LAMBDA_URI="arn:aws:apigateway:$REGION:lambda:path/2015-03-31/functions/$API_FN_ARN/invocations"
add_method() { # resource-id http-method request-params-json cache-keys...
  local rid=$1 verb=$2 params=$3; shift 3
  if ! aws apigateway get-method --rest-api-id "$API_ID" --resource-id "$rid" --http-method "$verb" >/dev/null 2>&1; then
    aws apigateway put-method --rest-api-id "$API_ID" --resource-id "$rid" --http-method "$verb" \
      --authorization-type COGNITO_USER_POOLS --authorizer-id "$AUTHORIZER_ID" --api-key-required \
      --request-parameters "$params" >/dev/null
    local cache=()
    [[ $# -gt 0 ]] && cache=(--cache-key-parameters "$@")
    aws apigateway put-integration --rest-api-id "$API_ID" --resource-id "$rid" --http-method "$verb" \
      --type AWS_PROXY --integration-http-method POST --uri "$LAMBDA_URI" "${cache[@]}" >/dev/null
  fi
}
LIST_PARAMS='{"method.request.header.Authorization":true,"method.request.querystring.status":false,"method.request.querystring.limit":false,"method.request.querystring.nextToken":false}'
ITEM_PARAMS='{"method.request.header.Authorization":true,"method.request.path.todoId":true}'
add_method "$TODOS_ID" GET "$LIST_PARAMS" method.request.header.Authorization method.request.querystring.status method.request.querystring.limit method.request.querystring.nextToken
add_method "$TODOS_ID" POST '{"method.request.header.Authorization":true}'
add_method "$ITEM_ID" GET "$ITEM_PARAMS" method.request.header.Authorization method.request.path.todoId
add_method "$ITEM_ID" PATCH "$ITEM_PARAMS"
add_method "$ITEM_ID" DELETE "$ITEM_PARAMS"

aws lambda add-permission --function-name TodoApi --statement-id apigw-invoke \
  --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:$REGION:$ACCOUNT_ID:$API_ID/*/*/*" >/dev/null 2>&1 || true

aws apigateway create-deployment --rest-api-id "$API_ID" --stage-name "$STAGE" \
  --cache-cluster-enabled --cache-cluster-size 0.5 --tracing-enabled >/dev/null
aws apigateway update-stage --rest-api-id "$API_ID" --stage-name "$STAGE" --patch-operations '[
  {"op":"replace","path":"/*/*/throttling/rateLimit","value":"50"},
  {"op":"replace","path":"/*/*/throttling/burstLimit","value":"100"},
  {"op":"replace","path":"/~1todos/GET/caching/enabled","value":"true"},
  {"op":"replace","path":"/~1todos/GET/caching/ttlInSeconds","value":"30"},
  {"op":"replace","path":"/~1todos~1{todoId}/GET/caching/enabled","value":"true"},
  {"op":"replace","path":"/~1todos~1{todoId}/GET/caching/ttlInSeconds","value":"30"}]' >/dev/null

if [[ -z ${API_KEY_ID:-} ]]; then
  setv API_KEY_ID aws apigateway create-api-key --name cloudfront-origin-key --enabled --query id --output text
fi
if [[ -z ${USAGE_PLAN_ID:-} ]]; then
  setv USAGE_PLAN_ID aws apigateway create-usage-plan --name web \
    --api-stages "apiId=$API_ID,stage=$STAGE" --throttle burstLimit=40,rateLimit=20 \
    --quota limit=10000,period=DAY --query id --output text
  aws apigateway create-usage-plan-key --usage-plan-id "$USAGE_PLAN_ID" --key-id "$API_KEY_ID" --key-type API_KEY >/dev/null
fi
API_KEY_VALUE=$(aws apigateway get-api-key --api-key "$API_KEY_ID" --include-value --query value --output text)
save API_DOMAIN "$API_ID.execute-api.$REGION.amazonaws.com"
done_ "https://$API_DOMAIN/$STAGE (cache 0.5 GB, TTL 30s on GETs)"

step "7. S3 bucket for the frontend (private, Block Public Access on)"
BUCKET="todo-frontend-$ACCOUNT_ID-$REGION"
if ! aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  if [[ $REGION == us-east-1 ]]; then
    aws s3api create-bucket --bucket "$BUCKET" >/dev/null
  else
    aws s3api create-bucket --bucket "$BUCKET" --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
  fi
  aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
fi
save BUCKET "$BUCKET"
done_ "$BUCKET"

step "8. AWS WAF web ACL (scope CLOUDFRONT, managed in us-east-1)"
if [[ -z ${WAF_ARN:-} ]]; then
  cat > /tmp/waf-rules.json <<'JSON'
[
  {"Name":"RateLimitPerIP","Priority":1,"Action":{"Block":{}},
   "Statement":{"RateBasedStatement":{"Limit":100,"EvaluationWindowSec":300,"AggregateKeyType":"IP",
     "ScopeDownStatement":{"ByteMatchStatement":{"SearchString":"/api/","FieldToMatch":{"UriPath":{}},
       "TextTransformations":[{"Priority":0,"Type":"NONE"}],"PositionalConstraint":"STARTS_WITH"}}}},
   "VisibilityConfig":{"SampledRequestsEnabled":true,"CloudWatchMetricsEnabled":true,"MetricName":"RateLimitPerIP"}},
  {"Name":"AWS-AWSManagedRulesAmazonIpReputationList","Priority":2,"OverrideAction":{"None":{}},
   "Statement":{"ManagedRuleGroupStatement":{"VendorName":"AWS","Name":"AWSManagedRulesAmazonIpReputationList"}},
   "VisibilityConfig":{"SampledRequestsEnabled":true,"CloudWatchMetricsEnabled":true,"MetricName":"IpReputation"}},
  {"Name":"AWS-AWSManagedRulesCommonRuleSet","Priority":3,"OverrideAction":{"None":{}},
   "Statement":{"ManagedRuleGroupStatement":{"VendorName":"AWS","Name":"AWSManagedRulesCommonRuleSet"}},
   "VisibilityConfig":{"SampledRequestsEnabled":true,"CloudWatchMetricsEnabled":true,"MetricName":"CommonRuleSet"}},
  {"Name":"AWS-AWSManagedRulesKnownBadInputsRuleSet","Priority":4,"OverrideAction":{"None":{}},
   "Statement":{"ManagedRuleGroupStatement":{"VendorName":"AWS","Name":"AWSManagedRulesKnownBadInputsRuleSet"}},
   "VisibilityConfig":{"SampledRequestsEnabled":true,"CloudWatchMetricsEnabled":true,"MetricName":"KnownBadInputs"}},
  {"Name":"GeoBlock","Priority":5,"Action":{"Block":{}},
   "Statement":{"GeoMatchStatement":{"CountryCodes":["KP"]}},
   "VisibilityConfig":{"SampledRequestsEnabled":true,"CloudWatchMetricsEnabled":true,"MetricName":"GeoBlock"}}
]
JSON
  WAF_JSON=$(aws wafv2 create-web-acl --cli-binary-format raw-in-base64-out --region us-east-1 --scope CLOUDFRONT --name todo-web-acl \
    --default-action Allow={} --rules file:///tmp/waf-rules.json \
    --visibility-config SampledRequestsEnabled=true,CloudWatchMetricsEnabled=true,MetricName=todo-web-acl \
    --query Summary --output json)
  save WAF_ARN "$(jq -r .ARN <<<"$WAF_JSON")"
  save WAF_ID "$(jq -r .Id <<<"$WAF_JSON")"
fi
done_ "$WAF_ARN"

step "9. CloudFront distribution (S3 via OAC, /api/* -> API Gateway with x-api-key origin header)"
if [[ -z ${OAC_ID:-} ]]; then
  setv OAC_ID aws cloudfront create-origin-access-control --origin-access-control-config \
    "Name=todo-oac-$ACCOUNT_ID,SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=s3" \
    --query OriginAccessControl.Id --output text
fi
if [[ -z ${DISTRIBUTION_ID:-} ]]; then
  jq -n --arg ref "todo-$(date +%s)" --arg bucket "$BUCKET.s3.$REGION.amazonaws.com" --arg oac "$OAC_ID" \
        --arg api "$API_DOMAIN" --arg key "$API_KEY_VALUE" --arg waf "$WAF_ARN" '{
    CallerReference: $ref, Comment: "Serverless To-Do", Enabled: true,
    DefaultRootObject: "index.html", PriceClass: "PriceClass_100", HttpVersion: "http2and3",
    IsIPV6Enabled: true, WebACLId: $waf,
    Origins: {Quantity: 2, Items: [
      {Id: "s3-site", DomainName: $bucket, OriginAccessControlId: $oac,
       S3OriginConfig: {OriginAccessIdentity: ""}},
      {Id: "api", DomainName: $api,
       CustomHeaders: {Quantity: 1, Items: [{HeaderName: "x-api-key", HeaderValue: $key}]},
       CustomOriginConfig: {HTTPPort: 80, HTTPSPort: 443, OriginProtocolPolicy: "https-only",
         OriginSslProtocols: {Quantity: 1, Items: ["TLSv1.2"]}}}]},
    DefaultCacheBehavior: {TargetOriginId: "s3-site", ViewerProtocolPolicy: "redirect-to-https",
      Compress: true, CachePolicyId: "658327ea-f89d-4fab-a63d-7e88639e58f6",
      AllowedMethods: {Quantity: 2, Items: ["GET","HEAD"], CachedMethods: {Quantity: 2, Items: ["GET","HEAD"]}}},
    CacheBehaviors: {Quantity: 1, Items: [
      {PathPattern: "/api/*", TargetOriginId: "api", ViewerProtocolPolicy: "https-only", Compress: true,
       CachePolicyId: "4135ea2d-6df8-44a3-9df3-4b5a84be39ad",
       OriginRequestPolicyId: "b689b0a8-53d0-40ab-baf2-68738e2966ac",
       AllowedMethods: {Quantity: 7, Items: ["GET","HEAD","OPTIONS","PUT","POST","PATCH","DELETE"],
         CachedMethods: {Quantity: 2, Items: ["GET","HEAD"]}}}]}
  }' > /tmp/cf-config.json
  CF_JSON=$(aws cloudfront create-distribution --distribution-config file:///tmp/cf-config.json --query Distribution --output json)
  rm -f /tmp/cf-config.json   # contains the API key
  save DISTRIBUTION_ID "$(jq -r .Id <<<"$CF_JSON")"
fi
save DISTRIBUTION_ARN "arn:aws:cloudfront::$ACCOUNT_ID:distribution/$DISTRIBUTION_ID"
setv CF_DOMAIN aws cloudfront get-distribution --id "$DISTRIBUTION_ID" --query Distribution.DomainName --output text

cat > /tmp/bucket-policy.json <<JSON
{"Version":"2012-10-17","Statement":[{"Sid":"AllowCloudFrontOAC","Effect":"Allow",
  "Principal":{"Service":"cloudfront.amazonaws.com"},"Action":"s3:GetObject",
  "Resource":"arn:aws:s3:::$BUCKET/*",
  "Condition":{"StringEquals":{"AWS:SourceArn":"$DISTRIBUTION_ARN"}}}]}
JSON
aws s3api put-bucket-policy --bucket "$BUCKET" --policy file:///tmp/bucket-policy.json
done_ "https://$CF_DOMAIN"

step "10. Wire Cognito <-> CloudFront, configure and upload the frontend"
SITE="https://$CF_DOMAIN/"
aws cognito-idp update-user-pool-client "${client_args[@]}" --client-id "$CLIENT_ID" \
  --callback-urls "[\"$SITE\"]" --logout-urls "[\"$SITE\"]" >/dev/null
aws lambda update-function-configuration --function-name TodoApi \
  --environment '{"Variables":{"TABLE_NAME":"'$TABLE'","STATUS_INDEX_NAME":"'$INDEX'","ALLOWED_ORIGIN":"https://'$CF_DOMAIN'","POWERTOOLS_SERVICE_NAME":"todo-api","POWERTOOLS_METRICS_NAMESPACE":"'$NAMESPACE'","POWERTOOLS_LOG_LEVEL":"INFO"}}' >/dev/null

BUILD=$(mktemp -d)
cp "$ROOT"/source/frontend/{index.html,app.js,styles.css} "$BUILD/"
sed -e "s#https://YOUR-DOMAIN-PREFIX.auth.YOUR-REGION.amazoncognito.com#$COGNITO_DOMAIN#" \
    -e "s#YOUR_APP_CLIENT_ID#$CLIENT_ID#" "$ROOT/source/frontend/config.js" > "$BUILD/config.js"
aws s3 sync "$BUILD" "s3://$BUCKET/" --delete --cache-control "no-cache" >/dev/null
rm -rf "$BUILD"
aws cloudfront create-invalidation --distribution-id "$DISTRIBUTION_ID" --paths '/*' >/dev/null
done_ "site uploaded, callback URL $SITE"

step "11. CloudWatch alarms -> SNS topic"
setv ALARM_TOPIC_ARN aws sns create-topic --name todo-alarms --query TopicArn --output text
if [[ -n ${ALARM_EMAIL:-} ]]; then
  aws sns subscribe --topic-arn "$ALARM_TOPIC_ARN" --protocol email --notification-endpoint "$ALARM_EMAIL" >/dev/null
  echo "    confirm the subscription email sent to $ALARM_EMAIL"
fi
aws cloudwatch put-metric-alarm --alarm-name todo-api-lambda-errors --namespace AWS/Lambda --metric-name Errors \
  --dimensions Name=FunctionName,Value=TodoApi --statistic Sum --period 300 --evaluation-periods 1 \
  --threshold 1 --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching \
  --alarm-actions "$ALARM_TOPIC_ARN"
aws cloudwatch put-metric-alarm --alarm-name todo-api-5xx --namespace AWS/ApiGateway --metric-name 5XXError \
  --dimensions Name=ApiName,Value=todo-api Name=Stage,Value="$STAGE" --statistic Sum --period 300 --evaluation-periods 1 \
  --threshold 5 --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching \
  --alarm-actions "$ALARM_TOPIC_ARN"
aws cloudwatch put-metric-alarm --region us-east-1 --alarm-name todo-waf-blocked --namespace AWS/WAFV2 --metric-name BlockedRequests \
  --dimensions Name=WebACL,Value=todo-web-acl Name=Rule,Value=ALL --statistic Sum --period 300 --evaluation-periods 1 \
  --threshold 100 --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching
done_ "todo-api-lambda-errors, todo-api-5xx, todo-waf-blocked"

cat <<EOF

=============================================================================
 Deployed.  (CloudFront takes ~5-10 minutes to finish propagating.)

 Site:        https://$CF_DOMAIN/
 API:         https://$CF_DOMAIN/api/todos
 Cognito:     $COGNITO_DOMAIN
 State file:  $STATE   (used by deployment/teardown.sh)

 Remember: WAF and the API Gateway cache are billed hourly.
 Delete everything with:  ./deployment/teardown.sh
=============================================================================
EOF
