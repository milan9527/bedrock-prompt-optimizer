#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_FILE="${ROOT}/.deploy/state.env"

if [[ ! -f "${STATE_FILE}" ]]; then
  echo "Missing ${STATE_FILE}; run scripts/deploy.sh first." >&2
  exit 1
fi

source "${STATE_FILE}"
cd "${ROOT}"

IMAGE_TAG="$(date -u +%Y%m%d%H%M%S)"
REPOSITORY_URI="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${REPOSITORY_NAME}"

echo "[1/5] Publishing backend image ${IMAGE_TAG}"
aws ecr get-login-password --region "${REGION}" |
  docker login --username AWS --password-stdin "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com" >/dev/null
docker build -t "${APP}:${IMAGE_TAG}" .
docker tag "${APP}:${IMAGE_TAG}" "${REPOSITORY_URI}:${IMAGE_TAG}"
docker push "${REPOSITORY_URI}:${IMAGE_TAG}" >/dev/null

echo "[2/5] Updating ECS task role"
aws iam put-role-policy \
  --role-name "${APP}-task" \
  --policy-name PromptOptimization \
  --policy-document "$(jq -cn --arg bucket "${BUCKET_NAME}" --arg region "${REGION}" --arg account "${ACCOUNT_ID}" '{
    Version:"2012-10-17",
    Statement:[
      {Effect:"Allow",Action:["bedrock:OptimizePrompt","bedrock:CreateAdvancedPromptOptimizationJob","bedrock:GetAdvancedPromptOptimizationJob","bedrock:ListAdvancedPromptOptimizationJobs","bedrock:TagResource"],Resource:"*"},
      {Effect:"Allow",Action:"bedrock-mantle:CreateInference",Resource:("arn:aws:bedrock-mantle:"+$region+":"+$account+":project/default")},
      {Effect:"Allow",Action:["bedrock:InvokeModel","bedrock:InvokeModelWithResponseStream"],Resource:[
        ("arn:aws:bedrock:"+$region+"::foundation-model/amazon.nova-pro-v1:0"),
        ("arn:aws:bedrock:"+$region+"::foundation-model/amazon.nova-lite-v1:0"),
        "arn:aws:bedrock:*::foundation-model/anthropic.claude-sonnet-4-6",
        ("arn:aws:bedrock:"+$region+"::foundation-model/meta.llama3-3-70b-instruct-v1:0"),
        ("arn:aws:bedrock:"+$region+"::foundation-model/mistral.mistral-large-2402-v1:0"),
        ("arn:aws:bedrock:"+$region+":"+$account+":inference-profile/us.anthropic.claude-sonnet-4-6")
      ]},
      {Effect:"Allow",Action:"s3:ListBucket",Resource:("arn:aws:s3:::"+$bucket),Condition:{StringLike:{"s3:prefix":["advanced/*"]}}},
      {Effect:"Allow",Action:["s3:GetObject","s3:PutObject"],Resource:("arn:aws:s3:::"+$bucket+"/advanced/*")}
    ]
  }')"

echo "[3/5] Registering and deploying a new task definition"
CURRENT_TASK_DEFINITION="$(aws ecs describe-task-definition --task-definition "${APP}" --region "${REGION}")"
NEW_TASK_DEFINITION="$(jq \
  --arg image "${REPOSITORY_URI}:${IMAGE_TAG}" \
  --arg bucket "${BUCKET_NAME}" \
  '.taskDefinition
  | {
      family,
      taskRoleArn,
      executionRoleArn,
      networkMode,
      containerDefinitions,
      volumes,
      placementConstraints,
      requiresCompatibilities,
      cpu,
      memory,
      runtimePlatform,
      ephemeralStorage
    }
  | .containerDefinitions[0].image = $image
  | .containerDefinitions[0].environment = [
      {name:"AWS_REGION",value:"us-east-1"},
      {name:"PORT",value:"8000"},
      {name:"ADVANCED_BUCKET",value:$bucket}
    ]
  | with_entries(select(.value != null))' <<<"${CURRENT_TASK_DEFINITION}")"
TASK_DEFINITION_ARN="$(aws ecs register-task-definition \
  --cli-input-json "${NEW_TASK_DEFINITION}" \
  --region "${REGION}" \
  --query 'taskDefinition.taskDefinitionArn' \
  --output text)"
aws ecs update-service \
  --cluster "${APP}" \
  --service "${APP}" \
  --task-definition "${TASK_DEFINITION_ARN}" \
  --region "${REGION}" >/dev/null

echo "[4/5] Uploading frontend and invalidating CloudFront"
aws s3 cp index.html "s3://${BUCKET_NAME}/index.html" --content-type text/html --cache-control "no-cache"
aws s3 cp styles.css "s3://${BUCKET_NAME}/styles.css" --content-type text/css --cache-control "public,max-age=86400"
aws s3 cp app.js "s3://${BUCKET_NAME}/app.js" --content-type application/javascript --cache-control "public,max-age=86400"
INVALIDATION_ID="$(aws cloudfront create-invalidation \
  --distribution-id "${DISTRIBUTION_ID}" \
  --paths "/*" \
  --query 'Invalidation.Id' \
  --output text)"

echo "[5/5] Waiting for ECS and CloudFront"
aws ecs wait services-stable --cluster "${APP}" --services "${APP}" --region "${REGION}"
aws cloudfront wait invalidation-completed \
  --distribution-id "${DISTRIBUTION_ID}" \
  --id "${INVALIDATION_ID}"

sed -i "s/^IMAGE_TAG=.*/IMAGE_TAG=${IMAGE_TAG}/" "${STATE_FILE}"
sed -i "s|^TASK_DEFINITION_ARN=.*|TASK_DEFINITION_ARN=${TASK_DEFINITION_ARN}|" "${STATE_FILE}"

echo "Update complete: ${APPLICATION_URL}"
