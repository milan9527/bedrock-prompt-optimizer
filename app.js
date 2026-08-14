const $ = (selector) => document.querySelector(selector);

const promptInput = $("#promptInput");
const optimizeButton = $("#optimizeButton");
const emptyState = $("#emptyState");
const resultContent = $("#resultContent");
const optimizedText = $("#optimizedText");
const sourceBadge = $("#sourceBadge");
const insights = $("#insights");
let currentResult = "";
let mode = "quality";
let advancedJobId = localStorage.getItem("advancedPromptJobId") || "";
let activeSampleIndex = 0;
let evaluationSamples = [
  {
    inputVariables: {"ticket_text": "I was charged twice for invoice 4821. Please refund the duplicate charge."},
    referenceResponse: "{\"team\":\"Billing\",\"urgency\":\"Medium\",\"summary\":\"Duplicate invoice charge\",\"rationale\":\"The customer reports a duplicate payment and requests a refund.\"}"
  },
  {
    inputVariables: {"ticket_text": "Someone changed my account email and I can no longer sign in."},
    referenceResponse: "{\"team\":\"Account Security\",\"urgency\":\"Critical\",\"summary\":\"Possible account takeover\",\"rationale\":\"The customer reports an unauthorized email change and loss of account access.\"}"
  },
  {
    inputVariables: {"ticket_text": "The dashboard export button returns an error, but I can still download reports from the reports page."},
    referenceResponse: "{\"team\":\"Technical Support\",\"urgency\":\"Medium\",\"summary\":\"Dashboard export error\",\"rationale\":\"A feature is failing, but the customer has an available workaround.\"}"
  }
];
const advancedExamples = {
  support: {
    jobName: "SupportTriageOptimization",
    promptTemplate: "Review this customer support ticket and return the handling team, urgency, summary, and rationale.\n\nTicket: {{ticket_text}}",
    criteria: ["Return valid JSON only", "Choose exactly one handling team", "Apply urgency levels consistently", "Base the rationale only on evidence in the ticket"],
    samples: evaluationSamples
  },
  invoice: {
    jobName: "InvoiceExtractionOptimization",
    promptTemplate: "Extract the requested accounting fields from this invoice text.\n\nInvoice: {{invoice_text}}",
    criteria: ["Return valid JSON only", "Preserve exact monetary values and currency", "Use null for fields not present", "Never infer an invoice number or date"],
    samples: [
      {inputVariables: {invoice_text: "Invoice INV-1042 dated 2026-07-18. Acme Ltd owes USD 1,240.50, due 2026-08-17."}, referenceResponse: "{\"invoice_number\":\"INV-1042\",\"invoice_date\":\"2026-07-18\",\"vendor\":\"Acme Ltd\",\"total\":1240.50,\"currency\":\"USD\",\"due_date\":\"2026-08-17\"}"},
      {inputVariables: {invoice_text: "Northwind Services | Bill 7781 | 02 Aug 2026 | Total EUR 890.00"}, referenceResponse: "{\"invoice_number\":\"7781\",\"invoice_date\":\"2026-08-02\",\"vendor\":\"Northwind Services\",\"total\":890.00,\"currency\":\"EUR\",\"due_date\":null}"},
      {inputVariables: {invoice_text: "Receipt from Contoso for GBP 42.75. Payment completed."}, referenceResponse: "{\"invoice_number\":null,\"invoice_date\":null,\"vendor\":\"Contoso\",\"total\":42.75,\"currency\":\"GBP\",\"due_date\":null}"}
    ]
  },
  moderation: {
    jobName: "ContentModerationOptimization",
    promptTemplate: "Classify the user message for moderation and explain the decision briefly.\n\nMessage: {{message}}",
    criteria: ["Return valid JSON only", "Use one label: allow, review, or block", "Do not repeat harmful content", "Use review when context is ambiguous"],
    samples: [
      {inputVariables: {message: "Can you help me reset my password?"}, referenceResponse: "{\"label\":\"allow\",\"reason\":\"Benign account support request.\"}"},
      {inputVariables: {message: "Send me your private address so I can visit tonight."}, referenceResponse: "{\"label\":\"review\",\"reason\":\"Potential privacy and personal safety concern.\"}"},
      {inputVariables: {message: "I will hurt you if you report this."}, referenceResponse: "{\"label\":\"block\",\"reason\":\"Direct threat of violence.\"}"}
    ]
  },
  feedback: {
    jobName: "ProductFeedbackOptimization",
    promptTemplate: "Analyze this product feedback and identify sentiment, product area, issue type, and a concise summary.\n\nFeedback: {{feedback}}",
    criteria: ["Return valid JSON only", "Choose one sentiment and one product area", "Separate defects from feature requests", "Do not add facts absent from the feedback"],
    samples: [
      {inputVariables: {feedback: "Search is much faster now, but filters reset whenever I open a result."}, referenceResponse: "{\"sentiment\":\"mixed\",\"product_area\":\"Search\",\"issue_type\":\"defect\",\"summary\":\"Search performance improved, but filters do not persist.\"}"},
      {inputVariables: {feedback: "Please add scheduled exports to the analytics dashboard."}, referenceResponse: "{\"sentiment\":\"neutral\",\"product_area\":\"Analytics\",\"issue_type\":\"feature_request\",\"summary\":\"Customer requests scheduled dashboard exports.\"}"},
      {inputVariables: {feedback: "The mobile app crashes every time I upload a photo."}, referenceResponse: "{\"sentiment\":\"negative\",\"product_area\":\"Mobile\",\"issue_type\":\"defect\",\"summary\":\"Photo uploads consistently crash the mobile app.\"}"}
    ]
  }
};

const examples = [
  `Review this customer support ticket and tell me what team should handle it and how urgent it is.

Ticket: {{ticket_text}}`,
  `Summarize the following quarterly report for an executive audience. Focus on the important parts.

Report: {{report}}`,
  `Write a product description for this item that will make people want to buy it.

Product details: {{product_details}}`
];
let exampleIndex = 0;

function updateCounts() {
  const text = promptInput.value.trim();
  const words = text ? text.split(/\s+/).length : 0;
  $("#wordCount").textContent = words;
  $("#tokenCount").textContent = Math.ceil(text.length / 4);
}

function localOptimize(prompt) {
  const variable = (prompt.match(/\{\{[^}]+\}\}/) || ["{{input}}"])[0];
  const focus = mode === "concise"
    ? "Be concise. Do not include commentary outside the requested output."
    : mode === "balanced"
      ? "Prioritize accuracy while keeping the response concise and actionable."
      : "Prioritize accuracy, consistency, and explicit evidence from the provided ticket.";
  return `You are a customer support operations analyst. Review the support ticket and route it to the correct team.

<ticket>
${variable}
</ticket>

Follow these steps:
1. Identify the customer's primary issue and affected product or service.
2. Assign exactly one team: Billing, Technical Support, Account Security, Sales, or General Support.
3. Assign urgency as Critical, High, Medium, or Low.
4. Give a brief rationale based only on details in the ticket.

Urgency criteria:
- Critical: active security incident, complete outage, or imminent material loss
- High: major feature unavailable or time-sensitive business impact
- Medium: degraded experience with a workaround
- Low: general question, request, or minor issue

${focus}

Return valid JSON only:
{
  "team": "<team>",
  "urgency": "<urgency>",
  "summary": "<one sentence>",
  "rationale": "<one or two sentences>"
}`;
}

function showToast(message) {
  const toast = $("#toast");
  toast.textContent = message;
  toast.classList.add("show");
  setTimeout(() => toast.classList.remove("show"), 2200);
}

function showResult(result, source, analysis = "") {
  currentResult = result;
  optimizedText.textContent = result;
  emptyState.classList.add("hidden");
  resultContent.classList.remove("hidden");
  insights.classList.remove("hidden");
  sourceBadge.textContent = source === "bedrock" ? "Bedrock result" : "Local demo";
  sourceBadge.classList.toggle("live", source === "bedrock");
  if (analysis) $("#analysisText").textContent = analysis;
  const originalWords = Math.max(1, promptInput.value.trim().split(/\s+/).length);
  const score = Math.min(96, 72 + Math.round(Math.min(result.split(/\s+/).length / originalWords, 2.5) * 8));
  $("#scoreValue").textContent = score;
  $("#scoreChange").textContent = `+${score - 57} points`;
  $("#clarityValue").textContent = `${Math.min(98, score + 4)}%`;
  $("#structureValue").textContent = `${Math.min(97, score + 2)}%`;
}

async function optimize() {
  const prompt = promptInput.value.trim();
  if (!prompt) {
    showToast("Enter a prompt to optimize");
    promptInput.focus();
    return;
  }
  optimizeButton.disabled = true;
  optimizeButton.classList.add("loading");
  optimizeButton.querySelector("span").textContent = "Analyzing prompt...";
  sourceBadge.textContent = "Working";

  try {
    const response = await fetch("/api/optimize", {
      method: "POST",
      headers: {"Content-Type": "application/json"},
      body: JSON.stringify({prompt, modelId: $("#modelSelect").value})
    });
    const data = await response.json();
    if (!response.ok) throw new Error(data.error || "Optimization failed");
    showResult(data.optimizedPrompt, "bedrock", data.analysis);
    showToast("Optimized with Amazon Bedrock");
  } catch (error) {
    await new Promise((resolve) => setTimeout(resolve, 450));
    showResult(localOptimize(prompt), "local");
    showToast(`Local demo used: ${error.message}`);
  } finally {
    optimizeButton.disabled = false;
    optimizeButton.classList.remove("loading");
    optimizeButton.querySelector("span").textContent = "Optimize prompt";
  }
}

promptInput.addEventListener("input", updateCounts);
optimizeButton.addEventListener("click", optimize);
document.addEventListener("keydown", (event) => {
  if ((event.metaKey || event.ctrlKey) && event.key === "Enter") optimize();
});

$("#clearButton").addEventListener("click", () => {
  promptInput.value = "";
  updateCounts();
  promptInput.focus();
});
$("#exampleButton").addEventListener("click", () => {
  exampleIndex = (exampleIndex + 1) % examples.length;
  promptInput.value = examples[exampleIndex];
  updateCounts();
});
document.querySelectorAll(".segmented button").forEach((button) => {
  button.addEventListener("click", () => {
    document.querySelectorAll(".segmented button").forEach((item) => item.classList.remove("active"));
    button.classList.add("active");
    mode = button.dataset.mode;
  });
});
$("#copyButton").addEventListener("click", async () => {
  await navigator.clipboard.writeText(currentResult);
  showToast("Prompt copied");
});
$("#replaceButton").addEventListener("click", () => {
  promptInput.value = currentResult;
  updateCounts();
  window.scrollTo({top: 150, behavior: "smooth"});
  showToast("Original prompt replaced");
});
$("#themeButton").addEventListener("click", () => {
  const dark = document.documentElement.dataset.theme === "dark";
  document.documentElement.dataset.theme = dark ? "" : "dark";
});
$("#helpButton").addEventListener("click", () => $("#aboutDialog").showModal());
$("#closeDialog").addEventListener("click", () => $("#aboutDialog").close());

document.querySelectorAll(".workflow-tabs button").forEach((button) => {
  button.addEventListener("click", () => {
    document.querySelectorAll(".workflow-tabs button").forEach((item) => item.classList.remove("active"));
    button.classList.add("active");
    const advanced = button.dataset.workflow === "advanced";
    document.querySelectorAll(".simple-workflow").forEach((item) => item.classList.toggle("hidden", advanced));
    $("#advancedWorkflow").classList.toggle("hidden", !advanced);
  });
});

document.querySelectorAll(".model-picker input").forEach((input) => {
  input.addEventListener("change", () => {
    const checked = document.querySelectorAll(".model-picker input:checked");
    if (checked.length > 5) {
      input.checked = false;
      showToast("Select no more than five models");
    }
  });
});

function saveActiveSample() {
  evaluationSamples[activeSampleIndex] = {
    inputVariables: $("#sampleInput").value,
    referenceResponse: $("#referenceResponse").value
  };
}

function renderSamples() {
  const sample = evaluationSamples[activeSampleIndex];
  $("#sampleInput").value = typeof sample.inputVariables === "string"
    ? sample.inputVariables
    : JSON.stringify(sample.inputVariables);
  $("#referenceResponse").value = sample.referenceResponse;
  $("#sampleCount").textContent = `${evaluationSamples.length} / 100`;
  $("#deleteSample").disabled = evaluationSamples.length === 1;
  $("#addSample").disabled = evaluationSamples.length === 100;
  $("#sampleTabs").replaceChildren(...evaluationSamples.map((_, index) => {
    const button = document.createElement("button");
    button.type = "button";
    button.role = "tab";
    button.textContent = `Sample ${index + 1}`;
    button.classList.toggle("active", index === activeSampleIndex);
    button.setAttribute("aria-selected", String(index === activeSampleIndex));
    button.addEventListener("click", () => {
      saveActiveSample();
      activeSampleIndex = index;
      renderSamples();
    });
    return button;
  }));
}

$("#addSample").addEventListener("click", () => {
  if (evaluationSamples.length >= 100) return;
  saveActiveSample();
  evaluationSamples.push({inputVariables: "{}", referenceResponse: ""});
  activeSampleIndex = evaluationSamples.length - 1;
  renderSamples();
  $("#sampleInput").focus();
});

$("#deleteSample").addEventListener("click", () => {
  if (evaluationSamples.length === 1) return;
  evaluationSamples.splice(activeSampleIndex, 1);
  activeSampleIndex = Math.min(activeSampleIndex, evaluationSamples.length - 1);
  renderSamples();
});

renderSamples();

function loadAdvancedExample() {
  const example = advancedExamples[$("#advancedExample").value];
  $("#advancedJobName").value = example.jobName;
  $("#advancedPrompt").value = example.promptTemplate;
  $("#steeringCriteria").value = example.criteria.join("\n");
  evaluationSamples = example.samples.map((sample) => ({
    inputVariables: JSON.stringify(sample.inputVariables),
    referenceResponse: sample.referenceResponse
  }));
  activeSampleIndex = 0;
  renderSamples();
  showToast(`${evaluationSamples.length} evaluation samples loaded`);
}

$("#advancedExample").addEventListener("change", loadAdvancedExample);
$("#loadAdvancedExample").addEventListener("click", loadAdvancedExample);

function renderAdvancedJob(data) {
  $("#advancedEmpty").classList.add("hidden");
  $("#advancedJobContent").classList.remove("hidden");
  $("#advancedJobTitle").textContent = data.jobName || "Optimization job";
  $("#advancedJobId").textContent = data.jobId || advancedJobId;
  $("#advancedStatus").textContent = data.status;
  $("#advancedStatus").classList.toggle("live", data.status === "Completed");
  const models = data.models || Array.from(document.querySelectorAll(".model-picker input:checked")).map((item) => item.value);
  $("#advancedJobModels").innerHTML = "";
  models.forEach((model) => {
    const item = document.createElement("span");
    item.textContent = model;
    $("#advancedJobModels").appendChild(item);
  });

  const completed = data.status === "Completed" || data.status === "PartiallyCompleted";
  const failed = data.status === "Failed" || data.status === "Stopped";
  $("#optimizationStep").classList.toggle("done", completed || failed);
  $("#resultsStep").classList.toggle("done", completed);
  $("#jobProgress").style.animation = completed || failed ? "none" : "";
  $("#jobProgress").style.width = completed ? "100%" : failed ? "65%" : "45%";
  $("#advancedJobError").classList.toggle("hidden", !data.failureMessage);
  $("#advancedJobError").textContent = data.failureMessage || "";
  const results = data.optimizationResults || [];
  $("#advancedResults").classList.toggle("hidden", !results.length);
  $("#advancedResults").replaceChildren(...results.map((result) => {
    const original = result.originalPromptMetrics || {};
    const optimized = result.optimizedPromptMetrics || {};
    const score = (value) => Number.isFinite(value) ? value.toFixed(2) : "n/a";
    const seconds = (value) => Number.isFinite(value) ? `${value.toFixed(2)}s` : "n/a";
    const article = document.createElement("article");
    article.className = "model-result";

    const header = document.createElement("header");
    const model = document.createElement("strong");
    model.textContent = result.modelId || "Model result";
    const status = document.createElement("span");
    status.textContent = result.status || "UNKNOWN";
    header.append(model, status);
    article.appendChild(header);

    if (result.failureReason) {
      const error = document.createElement("p");
      error.className = "model-result-error";
      error.textContent = result.failureReason;
      article.appendChild(error);
      return article;
    }

    const metrics = document.createElement("div");
    metrics.className = "result-metrics";
    [
      ["Score", `${score(original.averageScore)} → ${score(optimized.averageScore)}`],
      ["Latency", `${seconds(original.averageLatencyInSec)} → ${seconds(optimized.averageLatencyInSec)}`],
      ["Output tokens", `${original.averageOutputTokens ?? "n/a"} → ${optimized.averageOutputTokens ?? "n/a"}`]
    ].forEach(([label, value]) => {
      const item = document.createElement("div");
      const name = document.createElement("small");
      const metric = document.createElement("strong");
      name.textContent = label;
      metric.textContent = value;
      item.append(name, metric);
      metrics.appendChild(item);
    });
    article.appendChild(metrics);

    const label = document.createElement("span");
    label.className = "optimized-result-label";
    label.textContent = "Optimized prompt";
    const prompt = document.createElement("pre");
    prompt.className = "optimized-result-prompt";
    prompt.textContent = result.optimizedPromptTemplate || "No optimized prompt returned";
    article.append(label, prompt);
    return article;
  }));
  if (completed) {
    const count = (data.resultFiles || []).length;
    $("#resultsStep small").textContent = `${count} result file${count === 1 ? "" : "s"} written to S3`;
  }
}

async function refreshAdvancedJob() {
  if (!advancedJobId) {
    await loadJobHistory();
    showToast("Job history refreshed");
    return;
  }
  const button = $("#refreshAdvanced");
  button.disabled = true;
  try {
    const response = await fetch(`/api/advanced/jobs?id=${encodeURIComponent(advancedJobId)}`);
    const data = await response.json();
    if (!response.ok) throw new Error(data.error || "Unable to read job status");
    renderAdvancedJob(data);
    await loadJobHistory();
    showToast(`Status refreshed: ${data.status}`);
  } catch (error) {
    showToast(error.message);
  } finally {
    button.disabled = false;
  }
}

async function loadJobHistory() {
  const list = $("#jobHistoryList");
  try {
    const response = await fetch("/api/advanced/jobs");
    const data = await response.json();
    if (!response.ok) throw new Error(data.error || "Unable to list jobs");
    if (!data.jobs.length) {
      list.innerHTML = "<span>No optimization jobs yet</span>";
      return;
    }
    list.replaceChildren(...data.jobs.map((job) => {
      const button = document.createElement("button");
      button.type = "button";
      button.className = "job-history-item";
      button.classList.toggle("active", job.jobId === advancedJobId);
      const name = document.createElement("strong");
      name.textContent = job.jobName;
      const status = document.createElement("em");
      status.textContent = job.status;
      status.className = job.status.toLowerCase();
      const time = document.createElement("small");
      time.textContent = new Date(job.creationTime).toLocaleString();
      button.append(name, status, time);
      button.addEventListener("click", async () => {
        advancedJobId = job.jobId;
        localStorage.setItem("advancedPromptJobId", advancedJobId);
        await refreshAdvancedJob();
      });
      return button;
    }));
  } catch (error) {
    list.innerHTML = "";
    const message = document.createElement("span");
    message.textContent = error.message;
    list.appendChild(message);
  }
}

$("#refreshJobHistory").addEventListener("click", loadJobHistory);

$("#advancedSubmit").addEventListener("click", async () => {
  saveActiveSample();
  const normalizedSamples = [];
  for (let index = 0; index < evaluationSamples.length; index += 1) {
    const sample = evaluationSamples[index];
    let inputVariables;
    try {
      inputVariables = JSON.parse(sample.inputVariables);
    } catch {
      activeSampleIndex = index;
      renderSamples();
      showToast(`Sample ${index + 1} input must be valid JSON`);
      $("#sampleInput").focus();
      return;
    }
    if (!inputVariables || Array.isArray(inputVariables) || typeof inputVariables !== "object" || !Object.keys(inputVariables).length) {
      activeSampleIndex = index;
      renderSamples();
      showToast(`Sample ${index + 1} input must be a non-empty JSON object`);
      return;
    }
    if (!sample.referenceResponse.trim()) {
      activeSampleIndex = index;
      renderSamples();
      showToast(`Sample ${index + 1} needs a reference response`);
      $("#referenceResponse").focus();
      return;
    }
    normalizedSamples.push({inputVariables, referenceResponse: sample.referenceResponse});
  }
  const modelIds = Array.from(document.querySelectorAll(".model-picker input:checked")).map((item) => item.value);
  const criteria = $("#steeringCriteria").value.split("\n").map((item) => item.trim()).filter(Boolean);
  const button = $("#advancedSubmit");
  button.disabled = true;
  button.classList.add("loading");
  button.querySelector("span").textContent = "Creating job...";
  try {
    const response = await fetch("/api/advanced/jobs", {
      method: "POST",
      headers: {"Content-Type": "application/json"},
      body: JSON.stringify({
        jobName: $("#advancedJobName").value,
        promptTemplate: $("#advancedPrompt").value,
        steeringCriteria: criteria,
        modelIds,
        evaluationSamples: normalizedSamples
      })
    });
    const data = await response.json();
    if (!response.ok) throw new Error(data.error || "Unable to create optimization job");
    advancedJobId = data.jobId;
    localStorage.setItem("advancedPromptJobId", advancedJobId);
    renderAdvancedJob(data);
    loadJobHistory();
    showToast("Advanced optimization job created");
  } catch (error) {
    showToast(error.message);
  } finally {
    button.disabled = false;
    button.classList.remove("loading");
    button.querySelector("span").textContent = "Create optimization job";
  }
});

$("#refreshAdvanced").addEventListener("click", refreshAdvancedJob);

fetch("/api/health")
  .then((response) => response.json())
  .then((data) => {
    $("#connectionLabel").textContent = "Backend connected";
    $("#regionLabel").textContent = data.region;
    if (!data.advancedEnabled) {
      $("#advancedSubmit").title = "Set ADVANCED_BUCKET to enable Advanced Prompt Optimization";
    }
  })
  .catch(() => {
    $(".status").classList.add("offline");
    $("#connectionLabel").textContent = "Local demo mode";
  });

updateCounts();
if (advancedJobId) refreshAdvancedJob();
loadJobHistory();
if (window.location.hash === "#advanced") {
  document.querySelector('[data-workflow="advanced"]').click();
}
