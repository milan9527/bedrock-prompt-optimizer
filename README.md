# Amazon Bedrock Prompt Optimizer Demo

A responsive prompt workbench that calls Amazon Bedrock's simple Prompt Optimization API and falls back to a labeled local demonstration when Bedrock is unavailable.

It also supports Advanced Prompt Optimization jobs with evaluation samples,
ground-truth responses, steering criteria, and comparison across up to five models.

## Run

```bash
python3 -m pip install -r requirements.txt
python3 server.py
```

Open `http://localhost:8000`.

The server uses the standard AWS credential chain and `AWS_REGION` or `AWS_DEFAULT_REGION` (default: `us-east-1`).

## IAM

The caller needs permission to optimize prompts:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "bedrock:OptimizePrompt",
      "Resource": "*"
    }
  ]
}
```

Prompt optimization works best with English prompts around 1,000 tokens or less. Supported target models vary by region; the demo's model list uses models documented for simple prompt optimization in `us-east-1`.

## Environment

```bash
AWS_REGION=us-east-1 PORT=8000 python3 server.py
```

## Deploy to AWS

The AWS CLI deployment creates:

- Frontend: private S3 bucket behind CloudFront Origin Access Control
- Backend: ECS Fargate behind an Application Load Balancer
- Routing: CloudFront sends `/api/*` to the backend and all other paths to S3
- Security: origin verification header, least-privilege ECS task role, private S3 objects

```bash
./scripts/deploy.sh
```

The script uses direct AWS service APIs and does not use CloudFormation. Deployment
state and the final URL are written to `.deploy/state.env`.

Deploy later application revisions without recreating infrastructure:

```bash
./scripts/update.sh
```
