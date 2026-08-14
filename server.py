#!/usr/bin/env python3
import json
import os
import re
import time
import uuid
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError


ROOT = Path(__file__).resolve().parent
REGION = os.getenv("AWS_REGION", os.getenv("AWS_DEFAULT_REGION", "us-east-1"))
PORT = int(os.getenv("PORT", "8000"))
ADVANCED_BUCKET = os.getenv("ADVANCED_BUCKET", "")


class DemoHandler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def do_GET(self):
        request = urlparse(self.path)
        if request.path == "/api/health":
            self.send_json(
                200,
                {
                    "status": "ok",
                    "region": REGION,
                    "advancedEnabled": bool(ADVANCED_BUCKET),
                },
            )
            return
        if request.path == "/api/advanced/jobs":
            job_id = parse_qs(request.query).get("id", [""])[0]
            if job_id:
                self.get_advanced_job(job_id)
            else:
                self.list_advanced_jobs()
            return
        super().do_GET()

    def do_POST(self):
        request = urlparse(self.path)
        if request.path == "/api/advanced/jobs":
            self.create_advanced_job()
            return
        if request.path != "/api/optimize":
            self.send_json(404, {"error": "Not found"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
            payload = json.loads(self.rfile.read(length))
            prompt = payload.get("prompt", "").strip()
            model_id = payload.get("modelId", "").strip()
            if not prompt or not model_id:
                self.send_json(400, {"error": "prompt and modelId are required"})
                return
            if len(prompt) > 16000:
                self.send_json(400, {"error": "Prompt is too long for this demo"})
                return

            client = boto3.client(
                "bedrock-agent-runtime",
                region_name=REGION,
                config=Config(retries={"max_attempts": 5, "mode": "adaptive"}),
            )
            response = client.optimize_prompt(
                input={"textPrompt": {"text": prompt}},
                targetModelId=model_id,
            )

            analysis = ""
            optimized = ""
            for event in response["optimizedPrompt"]:
                if "analyzePromptEvent" in event:
                    analysis = event["analyzePromptEvent"].get("message", "")
                elif "optimizedPromptEvent" in event:
                    optimized = (
                        event["optimizedPromptEvent"]
                        .get("optimizedPrompt", {})
                        .get("textPrompt", {})
                        .get("text", "")
                    )
                else:
                    error_event = next(iter(event.values()), {})
                    message = error_event.get("message") if isinstance(error_event, dict) else None
                    if message:
                        raise RuntimeError(message)

            if not optimized:
                raise RuntimeError("Bedrock returned no optimized prompt")
            if optimized.startswith('"') and optimized.endswith('"'):
                try:
                    optimized = json.loads(optimized)
                except json.JSONDecodeError:
                    pass
            self.send_json(
                200,
                {
                    "optimizedPrompt": optimized,
                    "analysis": analysis,
                    "requestId": response.get("ResponseMetadata", {}).get("RequestId"),
                    "source": "bedrock",
                    "region": REGION,
                },
            )
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "Invalid JSON request"})
        except (ClientError, BotoCoreError, RuntimeError) as error:
            message = (
                error.response.get("Error", {}).get("Message", str(error))
                if isinstance(error, ClientError)
                else str(error)
            )
            self.send_json(502, {"error": message})

    def create_advanced_job(self):
        if not ADVANCED_BUCKET:
            self.send_json(503, {"error": "Advanced optimization is not configured"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            payload = json.loads(self.rfile.read(length))
            prompt_template = payload.get("promptTemplate", "").strip()
            criteria = [
                item.strip()
                for item in payload.get("steeringCriteria", [])
                if isinstance(item, str) and item.strip()
            ]
            samples = payload.get("evaluationSamples", [])
            model_ids = list(dict.fromkeys(payload.get("modelIds", [])))
            if not prompt_template or not criteria:
                self.send_json(400, {"error": "Prompt template and steering criteria are required"})
                return
            if not 1 <= len(samples) <= 100:
                self.send_json(400, {"error": "Provide between 1 and 100 evaluation samples"})
                return
            if not 1 <= len(model_ids) <= 5:
                self.send_json(400, {"error": "Select between 1 and 5 models"})
                return

            normalized_samples = []
            for sample in samples:
                variables = sample.get("inputVariables", {})
                reference = sample.get("referenceResponse", "").strip()
                if not isinstance(variables, dict) or not variables or not reference:
                    self.send_json(
                        400,
                        {"error": "Every sample requires input variables and a reference response"},
                    )
                    return
                normalized_samples.append(
                    {
                        "inputVariables": [variables],
                        "referenceResponse": reference,
                    }
                )

            timestamp = int(time.time())
            requested_name = re.sub(r"[^A-Za-z0-9]", "", payload.get("jobName", ""))
            job_name = (requested_name or f"PromptOptimization{timestamp}")[:100]
            job_key = f"advanced/input/{job_name}-{uuid.uuid4().hex[:8]}.jsonl"
            output_prefix = f"advanced/output/{job_name}-{timestamp}/"
            dataset = {
                "version": "bedrock-2026-05-14",
                "templateId": "prompt-template-1",
                "promptTemplate": prompt_template,
                "steeringCriteria": criteria,
                "evaluationSamples": normalized_samples,
            }
            model_configurations = []
            for model_id in model_ids:
                inference_config = {
                    "maxTokens": 1024,
                    "temperature": 0.2,
                }
                if "anthropic.claude" not in model_id:
                    inference_config["topP"] = 0.9
                model_configurations.append(
                    {
                        "modelId": model_id,
                        "inferenceConfig": inference_config,
                    }
                )

            s3 = boto3.client("s3", region_name=REGION)
            s3.put_object(
                Bucket=ADVANCED_BUCKET,
                Key=job_key,
                Body=(json.dumps(dataset, ensure_ascii=False) + "\n").encode("utf-8"),
                ContentType="application/x-ndjson",
                ServerSideEncryption="AES256",
            )
            bedrock = boto3.client(
                "bedrock",
                region_name=REGION,
                config=Config(retries={"max_attempts": 5, "mode": "adaptive"}),
            )
            response = bedrock.create_advanced_prompt_optimization_job(
                jobName=job_name,
                jobDescription="Created by the Prompt Optimizer demo",
                clientToken=str(uuid.uuid4()),
                inputConfig={"s3Uri": f"s3://{ADVANCED_BUCKET}/{job_key}"},
                outputConfig={"s3Uri": f"s3://{ADVANCED_BUCKET}/{output_prefix}"},
                modelConfigurations=model_configurations,
                tags=[{"key": "Application", "value": "PromptOptimizerDemo"}],
            )
            job_arn = response["jobArn"]
            self.send_json(
                202,
                {
                    "jobArn": job_arn,
                    "jobId": job_arn.rsplit("/", 1)[-1],
                    "jobName": job_name,
                    "status": "InProgress",
                },
            )
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "Invalid JSON request"})
        except (ClientError, BotoCoreError) as error:
            message = (
                error.response.get("Error", {}).get("Message", str(error))
                if isinstance(error, ClientError)
                else str(error)
            )
            self.send_json(502, {"error": message})

    def get_advanced_job(self, job_id):
        if not ADVANCED_BUCKET:
            self.send_json(503, {"error": "Advanced optimization is not configured"})
            return
        if not re.fullmatch(r"[A-Za-z0-9:/_-]{1,1011}", job_id):
            self.send_json(400, {"error": "A valid job ID is required"})
            return
        try:
            bedrock = boto3.client(
                "bedrock",
                region_name=REGION,
                config=Config(retries={"max_attempts": 5, "mode": "adaptive"}),
            )
            response = bedrock.get_advanced_prompt_optimization_job(jobIdentifier=job_id)
            result = {
                "jobArn": response["jobArn"],
                "jobId": response["jobArn"].rsplit("/", 1)[-1],
                "jobName": response["jobName"],
                "status": response["jobStatus"],
                "failureMessage": response.get("failureMessage"),
                "models": [
                    item["modelId"] for item in response.get("modelConfigurations", [])
                ],
                "outputUri": response["outputConfig"]["s3Uri"],
                "creationTime": response.get("creationTime"),
                "lastModifiedTime": response.get("lastModifiedTime"),
            }
            if response["jobStatus"] in ("Completed", "PartiallyCompleted", "Failed"):
                output_uri = response["outputConfig"]["s3Uri"]
                prefix = output_uri.split("/", 3)[3] if "/" in output_uri[5:] else ""
                s3 = boto3.client("s3", region_name=REGION)
                objects = s3.list_objects_v2(Bucket=ADVANCED_BUCKET, Prefix=prefix)
                result["resultFiles"] = [
                    {
                        "key": item["Key"],
                        "size": item["Size"],
                    }
                    for item in objects.get("Contents", [])
                ]
                result["optimizationResults"] = []
                for item in objects.get("Contents", []):
                    if not item["Key"].endswith("advanced_prompt_optimization_results.jsonl"):
                        continue
                    output = s3.get_object(Bucket=ADVANCED_BUCKET, Key=item["Key"])
                    for line in output["Body"].read().decode("utf-8").splitlines():
                        if not line.strip():
                            continue
                        document = json.loads(line)
                        for optimization in document.get("promptOptimizationResults", []):
                            result["optimizationResults"].append(
                                {
                                    "modelId": optimization.get("modelId"),
                                    "status": optimization.get("status"),
                                    "failureReason": optimization.get("failureReason"),
                                    "optimizedPromptTemplate": optimization.get(
                                        "optimizedPromptTemplate"
                                    ),
                                    "originalPromptMetrics": optimization.get(
                                        "originalPromptMetrics", {}
                                    ),
                                    "optimizedPromptMetrics": optimization.get(
                                        "optimizedPromptMetrics", {}
                                    ),
                                }
                            )
            self.send_json(200, result)
        except (ClientError, BotoCoreError) as error:
            message = (
                error.response.get("Error", {}).get("Message", str(error))
                if isinstance(error, ClientError)
                else str(error)
            )
            self.send_json(502, {"error": message})

    def list_advanced_jobs(self):
        if not ADVANCED_BUCKET:
            self.send_json(503, {"error": "Advanced optimization is not configured"})
            return
        try:
            bedrock = boto3.client(
                "bedrock",
                region_name=REGION,
                config=Config(retries={"max_attempts": 5, "mode": "adaptive"}),
            )
            paginator = bedrock.get_paginator("list_advanced_prompt_optimization_jobs")
            jobs = []
            for page in paginator.paginate(
                sortBy="CreationTime",
                sortOrder="Descending",
                PaginationConfig={"MaxItems": 50},
            ):
                for item in page.get("jobSummaries", []):
                    jobs.append(
                        {
                            "jobArn": item["jobArn"],
                            "jobId": item["jobArn"].rsplit("/", 1)[-1],
                            "jobName": item["jobName"],
                            "status": item["jobStatus"],
                            "creationTime": item.get("creationTime"),
                            "lastModifiedTime": item.get("lastModifiedTime"),
                        }
                    )
            self.send_json(200, {"jobs": jobs})
        except (ClientError, BotoCoreError) as error:
            message = (
                error.response.get("Error", {}).get("Message", str(error))
                if isinstance(error, ClientError)
                else str(error)
            )
            self.send_json(502, {"error": message})

    def send_json(self, status, data):
        body = json.dumps(data, default=str).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        print(f"[demo] {self.address_string()} {fmt % args}")


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), DemoHandler)
    print(f"Prompt Optimizer demo running at http://localhost:{PORT}")
    print(f"Bedrock region: {REGION}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
