#!/usr/bin/env bash
set -euo pipefail

REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
APP="bedrock-prompt-optimizer"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${ROOT}/.deploy"
STATE_FILE="${STATE_DIR}/state.env"

mkdir -p "${STATE_DIR}"
cd "${ROOT}"

command -v aws >/dev/null
command -v docker >/dev/null
command -v jq >/dev/null

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
BUCKET_NAME="${APP}-${ACCOUNT_ID}-${REGION}"
REPOSITORY_NAME="${APP}"
IMAGE_TAG="$(date -u +%Y%m%d%H%M%S)"
ORIGIN_SECRET="$(openssl rand -hex 24)"

echo "[1/10] Creating ECR repository and publishing image"
aws ecr describe-repositories --repository-names "${REPOSITORY_NAME}" --region "${REGION}" >/dev/null 2>&1 ||
  aws ecr create-repository \
    --repository-name "${REPOSITORY_NAME}" \
    --image-scanning-configuration scanOnPush=true \
    --image-tag-mutability IMMUTABLE \
    --region "${REGION}" >/dev/null
REPOSITORY_URI="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${REPOSITORY_NAME}"
aws ecr get-login-password --region "${REGION}" |
  docker login --username AWS --password-stdin "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com" >/dev/null
docker build -t "${APP}:${IMAGE_TAG}" .
docker tag "${APP}:${IMAGE_TAG}" "${REPOSITORY_URI}:${IMAGE_TAG}"
docker push "${REPOSITORY_URI}:${IMAGE_TAG}" >/dev/null
aws ecr put-lifecycle-policy \
  --repository-name "${REPOSITORY_NAME}" \
  --lifecycle-policy-text '{"rules":[{"rulePriority":1,"description":"Keep 10 images","selection":{"tagStatus":"any","countType":"imageCountMoreThan","countNumber":10},"action":{"type":"expire"}}]}' \
  --region "${REGION}" >/dev/null

echo "[2/10] Creating IAM roles"
TRUST_POLICY='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
if ! aws iam get-role --role-name "${APP}-execution" >/dev/null 2>&1; then
  aws iam create-role --role-name "${APP}-execution" --assume-role-policy-document "${TRUST_POLICY}" >/dev/null
  aws iam attach-role-policy \
    --role-name "${APP}-execution" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
fi
if ! aws iam get-role --role-name "${APP}-task" >/dev/null 2>&1; then
  aws iam create-role --role-name "${APP}-task" --assume-role-policy-document "${TRUST_POLICY}" >/dev/null
fi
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
      {Effect:"Allow",Action:["s3:ListBucket"],Resource:("arn:aws:s3:::"+$bucket),Condition:{StringLike:{"s3:prefix":["advanced/*"]}}},
      {Effect:"Allow",Action:["s3:GetObject","s3:PutObject"],Resource:("arn:aws:s3:::"+$bucket+"/advanced/*")}
    ]
  }')"
EXECUTION_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${APP}-execution"
TASK_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${APP}-task"
sleep 10

echo "[3/10] Creating VPC and public subnets"
VPC_ID="$(aws ec2 create-vpc --cidr-block 10.42.0.0/16 --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=${APP}}]" --region "${REGION}" --query Vpc.VpcId --output text)"
aws ec2 modify-vpc-attribute --vpc-id "${VPC_ID}" --enable-dns-support '{"Value":true}' --region "${REGION}"
aws ec2 modify-vpc-attribute --vpc-id "${VPC_ID}" --enable-dns-hostnames '{"Value":true}' --region "${REGION}"
IGW_ID="$(aws ec2 create-internet-gateway --tag-specifications "ResourceType=internet-gateway,Tags=[{Key=Name,Value=${APP}}]" --region "${REGION}" --query InternetGateway.InternetGatewayId --output text)"
aws ec2 attach-internet-gateway --internet-gateway-id "${IGW_ID}" --vpc-id "${VPC_ID}" --region "${REGION}"
mapfile -t AZS < <(aws ec2 describe-availability-zones --region "${REGION}" --filters Name=state,Values=available --query 'AvailabilityZones[0:2].ZoneName' --output text | tr '\t' '\n')
SUBNET_1="$(aws ec2 create-subnet --vpc-id "${VPC_ID}" --cidr-block 10.42.0.0/24 --availability-zone "${AZS[0]}" --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${APP}-public-a}]" --region "${REGION}" --query Subnet.SubnetId --output text)"
SUBNET_2="$(aws ec2 create-subnet --vpc-id "${VPC_ID}" --cidr-block 10.42.1.0/24 --availability-zone "${AZS[1]}" --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${APP}-public-b}]" --region "${REGION}" --query Subnet.SubnetId --output text)"
aws ec2 modify-subnet-attribute --subnet-id "${SUBNET_1}" --map-public-ip-on-launch --region "${REGION}"
aws ec2 modify-subnet-attribute --subnet-id "${SUBNET_2}" --map-public-ip-on-launch --region "${REGION}"
ROUTE_TABLE_ID="$(aws ec2 create-route-table --vpc-id "${VPC_ID}" --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=${APP}-public}]" --region "${REGION}" --query RouteTable.RouteTableId --output text)"
aws ec2 create-route --route-table-id "${ROUTE_TABLE_ID}" --destination-cidr-block 0.0.0.0/0 --gateway-id "${IGW_ID}" --region "${REGION}" >/dev/null
aws ec2 associate-route-table --route-table-id "${ROUTE_TABLE_ID}" --subnet-id "${SUBNET_1}" --region "${REGION}" >/dev/null
aws ec2 associate-route-table --route-table-id "${ROUTE_TABLE_ID}" --subnet-id "${SUBNET_2}" --region "${REGION}" >/dev/null

echo "[4/10] Creating security groups and load balancer"
ALB_SG_ID="$(aws ec2 create-security-group --group-name "${APP}-alb" --description "CloudFront origin access" --vpc-id "${VPC_ID}" --region "${REGION}" --query GroupId --output text)"
TASK_SG_ID="$(aws ec2 create-security-group --group-name "${APP}-task" --description "ALB to Fargate API" --vpc-id "${VPC_ID}" --region "${REGION}" --query GroupId --output text)"
aws ec2 authorize-security-group-ingress --group-id "${ALB_SG_ID}" --protocol tcp --port 80 --cidr 0.0.0.0/0 --region "${REGION}" >/dev/null
aws ec2 authorize-security-group-ingress --group-id "${TASK_SG_ID}" --ip-permissions "[{\"IpProtocol\":\"tcp\",\"FromPort\":8000,\"ToPort\":8000,\"UserIdGroupPairs\":[{\"GroupId\":\"${ALB_SG_ID}\"}]}]" --region "${REGION}" >/dev/null
ALB_ARN="$(aws elbv2 create-load-balancer --name "${APP}" --subnets "${SUBNET_1}" "${SUBNET_2}" --security-groups "${ALB_SG_ID}" --scheme internet-facing --type application --ip-address-type ipv4 --region "${REGION}" --query 'LoadBalancers[0].LoadBalancerArn' --output text)"
aws elbv2 wait load-balancer-available --load-balancer-arns "${ALB_ARN}" --region "${REGION}"
ALB_DNS="$(aws elbv2 describe-load-balancers --load-balancer-arns "${ALB_ARN}" --region "${REGION}" --query 'LoadBalancers[0].DNSName' --output text)"
TARGET_GROUP_ARN="$(aws elbv2 create-target-group --name "${APP}" --protocol HTTP --port 8000 --vpc-id "${VPC_ID}" --target-type ip --health-check-path /api/health --health-check-interval-seconds 30 --health-check-timeout-seconds 5 --healthy-threshold-count 2 --unhealthy-threshold-count 2 --matcher HttpCode=200 --region "${REGION}" --query 'TargetGroups[0].TargetGroupArn' --output text)"
aws elbv2 modify-target-group-attributes --target-group-arn "${TARGET_GROUP_ARN}" --attributes Key=deregistration_delay.timeout_seconds,Value=30 --region "${REGION}" >/dev/null
LISTENER_ARN="$(aws elbv2 create-listener --load-balancer-arn "${ALB_ARN}" --protocol HTTP --port 80 --default-actions 'Type=fixed-response,FixedResponseConfig={StatusCode=403,ContentType=application/json,MessageBody="{\"error\":\"Forbidden\"}"}' --region "${REGION}" --query 'Listeners[0].ListenerArn' --output text)"
CONDITIONS="$(jq -cn --arg secret "${ORIGIN_SECRET}" '[{"Field":"path-pattern","Values":["/api/*"]},{"Field":"http-header","HttpHeaderConfig":{"HttpHeaderName":"x-origin-verify","Values":[$secret]}}]')"
aws elbv2 create-rule --listener-arn "${LISTENER_ARN}" --priority 10 --conditions "${CONDITIONS}" --actions "Type=forward,TargetGroupArn=${TARGET_GROUP_ARN}" --region "${REGION}" >/dev/null

echo "[5/10] Creating ECS Fargate service"
aws logs create-log-group --log-group-name "/ecs/${APP}" --region "${REGION}" 2>/dev/null || true
aws logs put-retention-policy --log-group-name "/ecs/${APP}" --retention-in-days 7 --region "${REGION}"
aws ecs create-cluster --cluster-name "${APP}" --settings name=containerInsights,value=enabled --region "${REGION}" >/dev/null
TASK_DEFINITION="$(jq -cn \
  --arg family "${APP}" \
  --arg image "${REPOSITORY_URI}:${IMAGE_TAG}" \
  --arg executionRoleArn "${EXECUTION_ROLE_ARN}" \
  --arg taskRoleArn "${TASK_ROLE_ARN}" \
  --arg region "${REGION}" \
  --arg advancedBucket "${BUCKET_NAME}" \
  '{
    family:$family,
    networkMode:"awsvpc",
    requiresCompatibilities:["FARGATE"],
    cpu:"256",
    memory:"512",
    executionRoleArn:$executionRoleArn,
    taskRoleArn:$taskRoleArn,
    runtimePlatform:{cpuArchitecture:"X86_64",operatingSystemFamily:"LINUX"},
    containerDefinitions:[{
      name:"api",
      image:$image,
      essential:true,
      readonlyRootFilesystem:true,
      portMappings:[{containerPort:8000,protocol:"tcp"}],
      environment:[{name:"AWS_REGION",value:$region},{name:"PORT",value:"8000"},{name:"ADVANCED_BUCKET",value:$advancedBucket}],
      logConfiguration:{logDriver:"awslogs",options:{"awslogs-group":("/ecs/"+$family),"awslogs-region":$region,"awslogs-stream-prefix":"api","mode":"blocking"}},
      healthCheck:{command:["CMD-SHELL","python -c \"import urllib.request; urllib.request.urlopen(\u0027http://localhost:8000/api/health\u0027)\" || exit 1"],interval:30,timeout:5,retries:3,startPeriod:10}
    }]
  }')"
TASK_DEFINITION_ARN="$(aws ecs register-task-definition --cli-input-json "${TASK_DEFINITION}" --region "${REGION}" --query 'taskDefinition.taskDefinitionArn' --output text)"
NETWORK_CONFIG="awsvpcConfiguration={subnets=[${SUBNET_1},${SUBNET_2}],securityGroups=[${TASK_SG_ID}],assignPublicIp=ENABLED}"
aws ecs create-service \
  --cluster "${APP}" \
  --service-name "${APP}" \
  --task-definition "${TASK_DEFINITION_ARN}" \
  --desired-count 1 \
  --launch-type FARGATE \
  --platform-version LATEST \
  --network-configuration "${NETWORK_CONFIG}" \
  --load-balancers "targetGroupArn=${TARGET_GROUP_ARN},containerName=api,containerPort=8000" \
  --health-check-grace-period-seconds 60 \
  --deployment-configuration 'deploymentCircuitBreaker={enable=true,rollback=true},maximumPercent=200,minimumHealthyPercent=100' \
  --region "${REGION}" >/dev/null

echo "[6/10] Uploading frontend to private S3"
if ! aws s3api head-bucket --bucket "${BUCKET_NAME}" 2>/dev/null; then
  aws s3api create-bucket --bucket "${BUCKET_NAME}" --region "${REGION}" >/dev/null
fi
aws s3api put-public-access-block --bucket "${BUCKET_NAME}" --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket "${BUCKET_NAME}" --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
aws s3 cp index.html "s3://${BUCKET_NAME}/index.html" --content-type text/html --cache-control "no-cache"
aws s3 cp styles.css "s3://${BUCKET_NAME}/styles.css" --content-type text/css --cache-control "public,max-age=86400"
aws s3 cp app.js "s3://${BUCKET_NAME}/app.js" --content-type application/javascript --cache-control "public,max-age=86400"

echo "[7/10] Creating CloudFront OAC and distribution"
OAC_ID="$(aws cloudfront create-origin-access-control --origin-access-control-config "{\"Name\":\"${APP}-oac\",\"Description\":\"OAC for ${APP}\",\"SigningProtocol\":\"sigv4\",\"SigningBehavior\":\"always\",\"OriginAccessControlOriginType\":\"s3\"}" --query 'OriginAccessControl.Id' --output text)"
CACHE_OPTIMIZED_ID="$(aws cloudfront list-cache-policies --type managed --query "CachePolicyList.Items[?CachePolicy.CachePolicyConfig.Name=='Managed-CachingOptimized'].CachePolicy.Id | [0]" --output text)"
CACHE_DISABLED_ID="$(aws cloudfront list-cache-policies --type managed --query "CachePolicyList.Items[?CachePolicy.CachePolicyConfig.Name=='Managed-CachingDisabled'].CachePolicy.Id | [0]" --output text)"
ORIGIN_REQUEST_ID="$(aws cloudfront list-origin-request-policies --type managed --query "OriginRequestPolicyList.Items[?OriginRequestPolicy.OriginRequestPolicyConfig.Name=='Managed-AllViewerExceptHostHeader'].OriginRequestPolicy.Id | [0]" --output text)"
SECURITY_HEADERS_ID="$(aws cloudfront list-response-headers-policies --type managed --query "ResponseHeadersPolicyList.Items[?ResponseHeadersPolicy.ResponseHeadersPolicyConfig.Name=='Managed-SecurityHeadersPolicy'].ResponseHeadersPolicy.Id | [0]" --output text)"
DIST_CONFIG="$(jq -cn \
  --arg caller "${APP}-$(date +%s)" \
  --arg bucket "${BUCKET_NAME}.s3.${REGION}.amazonaws.com" \
  --arg alb "${ALB_DNS}" \
  --arg oac "${OAC_ID}" \
  --arg secret "${ORIGIN_SECRET}" \
  --arg optimized "${CACHE_OPTIMIZED_ID}" \
  --arg disabled "${CACHE_DISABLED_ID}" \
  --arg originRequest "${ORIGIN_REQUEST_ID}" \
  --arg securityHeaders "${SECURITY_HEADERS_ID}" \
  '{
    CallerReference:$caller,
    Comment:"Amazon Bedrock Prompt Optimizer",
    Enabled:true,
    PriceClass:"PriceClass_100",
    HttpVersion:"http2and3",
    IsIPV6Enabled:true,
    DefaultRootObject:"index.html",
    Origins:{Quantity:2,Items:[
      {Id:"s3-origin",DomainName:$bucket,OriginAccessControlId:$oac,S3OriginConfig:{OriginAccessIdentity:""},ConnectionAttempts:3,ConnectionTimeout:10},
      {Id:"api-origin",DomainName:$alb,CustomHeaders:{Quantity:1,Items:[{HeaderName:"x-origin-verify",HeaderValue:$secret}]},CustomOriginConfig:{HTTPPort:80,HTTPSPort:443,OriginProtocolPolicy:"http-only",OriginSslProtocols:{Quantity:1,Items:["TLSv1.2"]},OriginReadTimeout:60,OriginKeepaliveTimeout:5},ConnectionAttempts:3,ConnectionTimeout:10}
    ]},
    DefaultCacheBehavior:{TargetOriginId:"s3-origin",ViewerProtocolPolicy:"redirect-to-https",AllowedMethods:{Quantity:2,Items:["HEAD","GET"],CachedMethods:{Quantity:2,Items:["HEAD","GET"]}},Compress:true,CachePolicyId:$optimized,ResponseHeadersPolicyId:$securityHeaders},
    CacheBehaviors:{Quantity:1,Items:[{PathPattern:"/api/*",TargetOriginId:"api-origin",ViewerProtocolPolicy:"https-only",AllowedMethods:{Quantity:7,Items:["HEAD","DELETE","POST","GET","OPTIONS","PUT","PATCH"],CachedMethods:{Quantity:3,Items:["HEAD","GET","OPTIONS"]}},Compress:true,CachePolicyId:$disabled,OriginRequestPolicyId:$originRequest,ResponseHeadersPolicyId:$securityHeaders}]},
    Restrictions:{GeoRestriction:{RestrictionType:"none",Quantity:0}},
    ViewerCertificate:{CloudFrontDefaultCertificate:true,MinimumProtocolVersion:"TLSv1",CertificateSource:"cloudfront"}
  }')"
DIST_RESPONSE="$(aws cloudfront create-distribution --distribution-config "${DIST_CONFIG}")"
DISTRIBUTION_ID="$(jq -r '.Distribution.Id' <<<"${DIST_RESPONSE}")"
DISTRIBUTION_DOMAIN="$(jq -r '.Distribution.DomainName' <<<"${DIST_RESPONSE}")"
DISTRIBUTION_ARN="$(jq -r '.Distribution.ARN' <<<"${DIST_RESPONSE}")"
BUCKET_POLICY="$(jq -cn --arg bucket "${BUCKET_NAME}" --arg arn "${DISTRIBUTION_ARN}" '{
  Version:"2012-10-17",
  Statement:[
    {Sid:"AllowCloudFrontOAC",Effect:"Allow",Principal:{Service:"cloudfront.amazonaws.com"},Action:"s3:GetObject",Resource:("arn:aws:s3:::"+$bucket+"/*"),Condition:{StringEquals:{"AWS:SourceArn":$arn}}},
    {Sid:"DenyInsecureTransport",Effect:"Deny",Principal:"*",Action:"s3:*",Resource:[("arn:aws:s3:::"+$bucket),("arn:aws:s3:::"+$bucket+"/*")],Condition:{Bool:{"aws:SecureTransport":"false"}}}
  ]
}')"
aws s3api put-bucket-policy --bucket "${BUCKET_NAME}" --policy "${BUCKET_POLICY}"

cat >"${STATE_FILE}" <<EOF
REGION=${REGION}
ACCOUNT_ID=${ACCOUNT_ID}
APP=${APP}
BUCKET_NAME=${BUCKET_NAME}
REPOSITORY_NAME=${REPOSITORY_NAME}
IMAGE_TAG=${IMAGE_TAG}
VPC_ID=${VPC_ID}
IGW_ID=${IGW_ID}
SUBNET_1=${SUBNET_1}
SUBNET_2=${SUBNET_2}
ROUTE_TABLE_ID=${ROUTE_TABLE_ID}
ALB_SG_ID=${ALB_SG_ID}
TASK_SG_ID=${TASK_SG_ID}
ALB_ARN=${ALB_ARN}
ALB_DNS=${ALB_DNS}
TARGET_GROUP_ARN=${TARGET_GROUP_ARN}
LISTENER_ARN=${LISTENER_ARN}
TASK_DEFINITION_ARN=${TASK_DEFINITION_ARN}
OAC_ID=${OAC_ID}
DISTRIBUTION_ID=${DISTRIBUTION_ID}
DISTRIBUTION_DOMAIN=${DISTRIBUTION_DOMAIN}
APPLICATION_URL=https://${DISTRIBUTION_DOMAIN}
EOF
chmod 600 "${STATE_FILE}"

echo "[8/10] Waiting for ECS service stability"
aws ecs wait services-stable --cluster "${APP}" --services "${APP}" --region "${REGION}"

echo "[9/10] Waiting for CloudFront deployment"
aws cloudfront wait distribution-deployed --id "${DISTRIBUTION_ID}"

echo "[10/10] Deployment complete"
echo "Application URL: https://${DISTRIBUTION_DOMAIN}"
