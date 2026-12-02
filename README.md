# Serverless To-Do API

Graduation project for the AWS Solutions Architect – Associate track
(Project 3: Serverless REST API with Cognito Auth, DynamoDB & WAF).

A to-do app where each user signs in with Cognito and manages their own tasks through a REST API.
The frontend is a static site on S3 served by CloudFront. The API runs on API Gateway and Lambda, data is
stored in DynamoDB, and AWS WAF filters traffic in front of everything.

## Architecture

![Architecture](architecture.png)

The diagram source is [`architecture.drawio`](architecture.drawio).

Request flow:

1. The browser loads the site from CloudFront. WAF checks every request at the edge.
2. The user signs in on the Cognito hosted page (OAuth 2.0 authorization code + PKCE) and gets a JWT.
3. The app calls `/api/todos` on the same CloudFront domain with the token. CloudFront forwards `/api/*`
   to API Gateway and adds an `x-api-key` header.
4. API Gateway checks the API key and validates the token with a Cognito authorizer, then invokes Lambda.
5. Lambda reads the user id from the token claims and reads or writes that user's items in DynamoDB.
6. Changes go to a DynamoDB stream. A second Lambda writes an audit log and custom metrics to CloudWatch.

## AWS services

| Service | Used for |
|---|---|
| CloudFront | HTTPS entry point for the site (`/*` → S3) and the API (`/api/*` → API Gateway) |
| AWS WAF | Rate limit (100 requests / 5 min per IP), IP reputation, common rule set, known bad inputs, geo block |
| S3 | Frontend files. The bucket is private and only CloudFront can read it (Origin Access Control) |
| Cognito | Sign up / sign in, email verification, JWT tokens |
| API Gateway (REST) | Routes, Cognito authorizer, API key + usage plan, throttling, 30 s response cache on GETs |
| Lambda | `TodoApi` (CRUD) and `TodoStreamProcessor` (DynamoDB Streams consumer), Python 3.13 |
| DynamoDB | `Todos` table, on-demand capacity, GSI and stream |
| X-Ray | Tracing from API Gateway through Lambda to DynamoDB |
| CloudWatch + SNS | Logs, custom metrics, alarms on Lambda errors, API 5XX and WAF blocks |
| IAM | One least-privilege role per Lambda function |

## Design decisions

- **WAF is attached to CloudFront, not API Gateway.** WAF sees the real client IP and
  country, so the rate limit and geo rule work correctly.
- **The API can't be called directly.** Every method requires an API key, and only CloudFront knows it
  (it's set as an origin header, never sent to the browser). Direct calls to the `execute-api` URL are
  rejected.
- **Users only see their own data.** Lambda takes the user id from the verified token, never from the
  request. The table key is `userId` (partition) + `todoId` (sort), so every query is limited to one user.
- **No scans.** A GSI (`StatusIndex`: `userId` + `status#createdAt`) lists a user's open or done
  tasks in date order with a single query.
- **Safe caching.** API Gateway caches GET responses for 30 s, and the `Authorization` header is part of
  the cache key.
- **Least privilege.** The API function can only `GetItem/PutItem/UpdateItem/DeleteItem/Query` on this
  table and its index ([policy](deployment/todo-api-policy.json)). The stream function can only read the stream.
- **REST API instead of HTTP API.** HTTP APIs don't support caching, usage plans, API keys or WAF.

## API

All endpoints need `Authorization: <Cognito ID token>`.

| Method | Path | Description |
|---|---|---|
| GET | `/todos?status=OPEN\|DONE&limit=&nextToken=` | List my to-dos (paginated) |
| POST | `/todos` | Create `{title, description?, priority?, dueDate?}` |
| GET | `/todos/{todoId}` | Get one |
| PATCH | `/todos/{todoId}` | Update any of `title, description, priority, dueDate, status` |
| DELETE | `/todos/{todoId}` | Delete |

## Repository index

| Path | Contents |
|---|---|
| [`architecture.png`](architecture.png) / [`architecture.drawio`](architecture.drawio) | Architecture diagram (image and editable source) |
| [`source/backend/todo_api/app.py`](source/backend/todo_api/app.py) | `TodoApi` Lambda: CRUD handler |
| [`source/backend/stream_processor/app.py`](source/backend/stream_processor/app.py) | `TodoStreamProcessor` Lambda: DynamoDB Streams consumer |
| [`source/frontend/`](source/frontend) | Static web app (`index.html`, `app.js`, `styles.css`, `config.js`) |
| [`source/tests/`](source/tests) | Unit tests (pytest + moto) |
| [`source/requirements-dev.txt`](source/requirements-dev.txt) | Test dependencies |
| [`deployment/deploy.sh`](deployment/deploy.sh) | Creates the whole stack with the AWS CLI |
| [`deployment/teardown.sh`](deployment/teardown.sh) | Deletes the stack |
| [`deployment/build-lambda-packages.sh`](deployment/build-lambda-packages.sh) | Zips the Lambda functions |
| [`deployment/todo-api-policy.json`](deployment/todo-api-policy.json) | IAM policy for the `TodoApi` function |
| [`images/`](images) | Screenshots from the deployment |

## Deployment

Run it from AWS CloudShell:

```bash
git clone https://github.com/mahgob601/manara-serverless-todo-api.git
cd manara-serverless-todo-api
AWS_REGION=eu-central-1 ./deployment/deploy.sh
```

The script creates everything in the diagram and prints the site URL. Resource ids are saved in
`~/todo-deploy.env`.

## Testing

Unit tests:

```bash
cd source
pip install -r requirements-dev.txt
pytest
```

Checks against the live deployment:

| Check | Result |
|---|---|
| Site served from S3 through CloudFront | 200 |
| `GET /api/todos` without a token | 401 (Cognito authorizer) |
| `/api/todos?q=<script>alert(1)</script>` | 403 (WAF common rule set) |
| ~700 requests within 5 minutes from one IP | blocked with 403 after the limit (WAF rate rule) |
| Sign up, sign in, create, complete, filter by status | works |

## Screenshots

App signed in:

![App](images/app-live.png)

Cognito sign-in page:

![Cognito](images/cognito-login.png)

DynamoDB items:

![DynamoDB](images/dynamodb-items.png)

API Gateway methods with the Cognito authorizer and API key:

![API Gateway](images/apigateway-resources.png)

X-Ray trace map:

![X-Ray](images/xray-trace-map.png)

WAF rate rule blocking requests:

![WAF](images/waf-rate-limit-blocks.png)

## Cleanup

```bash
./deployment/teardown.sh
```
