#!/usr/bin/env bash
# =============================================================================
# One-Command Customer Deployment Script:
#   Google Sheets Analyst Agent (Gemini Helium) -> Vertex AI Agent Engine
#   + Optional Gemini Enterprise Registration & Drive OAuth Authorization
# =============================================================================
set -euo pipefail

# --- Configuration (override via env vars or pass interactively) ---
PROJECT_ID="${PROJECT_ID:-}"
REGION="${REGION:-us-central1}"
DISPLAY_NAME="${DISPLAY_NAME:-Google Sheets Analyst Agent (Helium)}"
DESCRIPTION="${DESCRIPTION:-Google Sheets & CSV Data Science Agent powered by Gemini Helium (MEDIUM thinking) and DuckDB SQL}"
GOOGLE_CLIENT_ID="${GOOGLE_CLIENT_ID:-}"
GOOGLE_CLIENT_SECRET="${GOOGLE_CLIENT_SECRET:-}"
GCS_OUTPUT_BUCKET="${GCS_OUTPUT_BUCKET:-}"
AGENT_ENGINE_ID="${AGENT_ENGINE_ID:-}"          # Optional: set to update an existing Agent Engine in-place

# Existing Gemini Enterprise App Integration
GE_APP_ID="${GE_APP_ID:-}"                      # Optional: auto-discovered from existing GE apps if omitted
GE_LOCATION="${GE_LOCATION:-global}"            # global | us | eu
GE_SHARING_SCOPE="${GE_SHARING_SCOPE:-ALL_USERS}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENT_DIR_NAME="$(basename "$SCRIPT_DIR")"
PARENT_DIR="$(dirname "$SCRIPT_DIR")"
VENV_DIR="${VENV_DIR:-${SCRIPT_DIR}/.venv}"

# --- Interactive fallbacks for required values ---
if [[ -z "$PROJECT_ID" ]]; then
  read -rp "Enter GCP Project ID: " PROJECT_ID
fi
if [[ -z "$GOOGLE_CLIENT_ID" ]]; then
  read -rp "Enter OAuth 2.0 Web Client ID (for Drive access): " GOOGLE_CLIENT_ID
fi
if [[ -z "$GOOGLE_CLIENT_SECRET" ]]; then
  read -rsp "Enter OAuth 2.0 Web Client Secret: " GOOGLE_CLIENT_SECRET
  echo ""
fi

PROJECT_NUM="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
echo "==> Deploying to Project: ${PROJECT_ID} (${PROJECT_NUM}), Region: ${REGION}"

# --- 1. Enable Required APIs ---
echo "==> [1/6] Enabling required GCP APIs..."
gcloud services enable \
  aiplatform.googleapis.com \
  drive.googleapis.com \
  discoveryengine.googleapis.com \
  --project="$PROJECT_ID"

# Ensure service agents exist
gcloud beta services identity create --service=aiplatform.googleapis.com --project="$PROJECT_ID" >/dev/null 2>&1 || true
gcloud beta services identity create --service=discoveryengine.googleapis.com --project="$PROJECT_ID" >/dev/null 2>&1 || true

# --- 2. Configure IAM Roles ---
echo "==> [2/6] Granting required IAM roles to service agents..."
RE_SA="service-${PROJECT_NUM}@gcp-sa-aiplatform-re.iam.gserviceaccount.com"
DE_SA="service-${PROJECT_NUM}@gcp-sa-discoveryengine.iam.gserviceaccount.com"

for ROLE in roles/serviceusage.serviceUsageConsumer roles/aiplatform.user; do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${RE_SA}" \
    --role="$ROLE" \
    --condition=None --quiet >/dev/null 2>&1 || echo "  (Note: ${RE_SA} may be created on first deploy; re-run IAM grant if needed)"
done

gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${DE_SA}" \
  --role="roles/aiplatform.user" \
  --condition=None --quiet >/dev/null 2>&1 || true

# --- 3. Verify Gemini Helium Access ---
echo "==> [3/6] Verifying gemini-helium access in ${PROJECT_ID} (global)..."
ACCESS_TOKEN="$(gcloud auth application-default print-access-token 2>/dev/null || gcloud auth print-access-token 2>/dev/null)"
HELIUM_CHECK="$(curl -s -o /dev/null -w "%{http_code}" -X POST \
  -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  -H "X-Goog-User-Project: ${PROJECT_ID}" \
  -H "Content-Type: application/json" \
  "https://aiplatform.googleapis.com/v1/projects/${PROJECT_ID}/locations/global/publishers/google/models/gemini-helium:generateContent" \
  -d '{"contents":[{"role":"user","parts":[{"text":"OK"}]}]}')"

if [[ "$HELIUM_CHECK" != "200" ]]; then
  echo "ERROR: gemini-helium check returned HTTP ${HELIUM_CHECK} in project ${PROJECT_ID}."
  echo "Ensure the project has Vertex AI / Gemini Helium access and ADC is authenticated (gcloud auth application-default login)."
  exit 1
fi
echo "  gemini-helium verified (HTTP 200)."

# --- 4. Prepare Python Environment & .env ---
echo "==> [4/6] Preparing local ADK deployment venv and .env..."
if [[ ! -d "$VENV_DIR" ]]; then
  python3 -m venv "$VENV_DIR"
  "${VENV_DIR}/bin/pip" install --quiet --upgrade pip
  "${VENV_DIR}/bin/pip" install --quiet "google-adk[gcp]>=2.13.0" "google-genai>=2.34.0" python-dotenv
fi

# Write .env without empty values (Agent Engine rejects blank env values)
{
  echo "GOOGLE_CLOUD_PROJECT=${PROJECT_ID}"
  echo "GOOGLE_CLOUD_LOCATION=global"
  echo "GOOGLE_GENAI_USE_VERTEXAI=True"
  [[ -n "$GOOGLE_CLIENT_ID" ]] && echo "GOOGLE_CLIENT_ID=${GOOGLE_CLIENT_ID}"
  [[ -n "$GOOGLE_CLIENT_SECRET" ]] && echo "GOOGLE_CLIENT_SECRET=${GOOGLE_CLIENT_SECRET}"
  [[ -n "$GCS_OUTPUT_BUCKET" ]] && echo "GCS_OUTPUT_BUCKET=${GCS_OUTPUT_BUCKET}"
} > "${SCRIPT_DIR}/.env"

# --- 5. Deploy to Vertex AI Agent Engine ---
echo "==> [5/6] Deploying to Vertex AI Agent Engine (${REGION})..."
DEPLOY_ARGS=(
  deploy agent_engine
  --project="$PROJECT_ID"
  --region="$REGION"
  --display_name="$DISPLAY_NAME"
  --description="$DESCRIPTION"
)
if [[ -n "$AGENT_ENGINE_ID" ]]; then
  DEPLOY_ARGS+=(--agent_engine_id="$AGENT_ENGINE_ID")
fi

DEPLOY_LOG="$(mktemp)"
(cd "$PARENT_DIR" && "${VENV_DIR}/bin/adk" "${DEPLOY_ARGS[@]}" "$AGENT_DIR_NAME") 2>&1 | tee "$DEPLOY_LOG"

RE_RESOURCE="$(grep -oE "projects/[^/]+/locations/[^/]+/reasoningEngines/[0-9]+" "$DEPLOY_LOG" | tail -n 1 || true)"
rm -f "$DEPLOY_LOG"

if [[ -z "$RE_RESOURCE" ]]; then
  echo "ERROR: Could not parse deployed Reasoning Engine resource name."
  exit 1
fi
RE_ID="${RE_RESOURCE##*/}"
RE_RESOURCE_NUM="projects/${PROJECT_NUM}/locations/${REGION}/reasoningEngines/${RE_ID}"

# Re-apply Reasoning Engine SA IAM in case this was the very first Agent Engine in the project
for ROLE in roles/serviceusage.serviceUsageConsumer roles/aiplatform.user; do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${RE_SA}" \
    --role="$ROLE" \
    --condition=None --quiet >/dev/null 2>&1 || true
done

echo ""
echo "✅ Deployed Agent Engine: ${RE_RESOURCE_NUM}"
echo "   Playground: https://console.cloud.google.com/vertex-ai/agents/agent-engines/locations/${REGION}/agent-engines/${RE_ID}/playground?project=${PROJECT_ID}"

# --- 6. Register in Existing Gemini Enterprise App ---
echo ""
echo "==> [6/6] Integrating with existing Gemini Enterprise app (${GE_LOCATION})..."
if [[ "$GE_LOCATION" == "global" ]]; then
  DE_HOST="discoveryengine.googleapis.com"
else
  DE_HOST="${GE_LOCATION}-discoveryengine.googleapis.com"
fi

ACCESS_TOKEN="$(gcloud auth application-default print-access-token 2>/dev/null || gcloud auth print-access-token 2>/dev/null)"

# Auto-discover existing Gemini Enterprise apps if GE_APP_ID was not explicitly passed
if [[ -z "$GE_APP_ID" ]]; then
  GE_APPS=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && GE_APPS+=("$line")
  done < <(
    curl -s \
      -H "Authorization: Bearer ${ACCESS_TOKEN}" \
      -H "X-Goog-User-Project: ${PROJECT_ID}" \
      "https://${DE_HOST}/v1alpha/projects/${PROJECT_ID}/locations/${GE_LOCATION}/collections/default_collection/engines" \
      | python3 -c "
import sys, json
d = json.load(sys.stdin)
for e in d.get('engines', []):
    eid = e['name'].split('/')[-1]
    print(f\"{eid}|{e.get('displayName', eid)}\")
"
  )

  if [[ ${#GE_APPS[@]} -eq 0 ]]; then
    echo "ERROR: No existing Gemini Enterprise apps found in ${PROJECT_ID} (${GE_LOCATION})."
    echo "Set GE_LOCATION (global/us/eu) or GE_APP_ID explicitly and re-run."
    exit 1
  elif [[ ${#GE_APPS[@]} -eq 1 ]]; then
    GE_APP_ID="${GE_APPS[0]%%|*}"
    echo "  Auto-selected existing Gemini Enterprise app: ${GE_APPS[0]#*|} (${GE_APP_ID})"
  else
    echo "  Found existing Gemini Enterprise apps in ${PROJECT_ID} (${GE_LOCATION}):"
    for i in "${!GE_APPS[@]}"; do
      echo "    [$((i+1))] ${GE_APPS[$i]#*|}  (${GE_APPS[$i]%%|*})"
    done
    read -rp "  Select app number to register the agent into [1-${#GE_APPS[@]}]: " APP_CHOICE
    IDX=$((APP_CHOICE - 1))
    if [[ $IDX -lt 0 || $IDX -ge ${#GE_APPS[@]} ]]; then
      echo "ERROR: Invalid selection."
      exit 1
    fi
    GE_APP_ID="${GE_APPS[$IDX]%%|*}"
    echo "  Selected: ${GE_APPS[$IDX]#*|} (${GE_APP_ID})"
  fi
fi

AUTH_ID="sheets-analyst-auth-$(date +%s)"

python3 - "$DE_HOST" "$PROJECT_ID" "$PROJECT_NUM" "$GE_LOCATION" "$GE_APP_ID" "$AUTH_ID" "$GOOGLE_CLIENT_ID" "$GOOGLE_CLIENT_SECRET" "$DISPLAY_NAME" "$DESCRIPTION" "$RE_RESOURCE_NUM" "$GE_SHARING_SCOPE" "$ACCESS_TOKEN" << 'PYEOF'
import sys, json, urllib.request, urllib.parse, urllib.error

(de_host, project, project_num, ge_loc, app_id, auth_id,
 client_id, client_secret, display_name, description,
 re_resource, sharing_scope, token) = sys.argv[1:]

def post_json(url, body):
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "X-Goog-User-Project": project,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        print(f"HTTP {e.code} error calling {url}:\n{e.read().decode('utf-8')}", file=sys.stderr)
        sys.exit(1)

# 1. Create dedicated Drive OAuth Authorization
auth_uri = (
    "https://accounts.google.com/o/oauth2/v2/auth"
    f"?client_id={urllib.parse.quote(client_id)}"
    f"&redirect_uri={urllib.parse.quote('https://vertexaisearch.cloud.google.com/static/oauth/oauth.html', safe='')}"
    f"&scope={urllib.parse.quote('https://www.googleapis.com/auth/drive', safe='')}"
    "&include_granted_scopes=true&response_type=code&access_type=offline&prompt=consent"
)
auth_resp = post_json(
    f"https://{de_host}/v1alpha/projects/{project}/locations/{ge_loc}/authorizations?authorizationId={auth_id}",
    {
        "displayName": auth_id,
        "serverSideOauth2": {
            "clientId": client_id,
            "clientSecret": client_secret,
            "authorizationUri": auth_uri,
            "tokenUri": "https://oauth2.googleapis.com/token",
        },
    },
)
auth_name = auth_resp["name"]
print(f"  Created GE Authorization: {auth_name}")

# 2. Register Agent Engine in Existing Gemini Enterprise App
agent_resp = post_json(
    f"https://{de_host}/v1alpha/projects/{project}/locations/{ge_loc}/collections/default_collection/engines/{app_id}/assistants/default_assistant/agents",
    {
        "displayName": display_name,
        "description": description,
        "adkAgentDefinition": {
            "toolSettings": {
                "toolDescription": "Analyze Google Sheets, Excel, or CSV files from Google Drive using DuckDB SQL and generate Python visualizations."
            },
            "provisionedReasoningEngine": {
                "reasoningEngine": re_resource
            },
        },
        "authorizationConfig": {
            "toolAuthorizations": [auth_name]
        },
        "agentInvocationSpec": {
            "invocationMode": "AUTOMATIC"
        },
        "sharingConfig": {
            "scope": sharing_scope
        },
    },
)
print(f"  Registered GE Agent: {agent_resp['name']} (state={agent_resp.get('state')})")
PYEOF

# Fetch direct Gemini Enterprise Web App URL from default_search_widget_config
WEB_APP_CID="$(curl -s \
  -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  -H "X-Goog-User-Project: ${PROJECT_ID}" \
  "https://${DE_HOST}/v1alpha/projects/${PROJECT_ID}/locations/${GE_LOCATION}/collections/default_collection/engines/${GE_APP_ID}/widgetConfigs/default_search_widget_config" \
  | python3 -c "import sys,json; print(json.load(sys.stdin).get('configId',''))" 2>/dev/null || true)"

echo "✅ Gemini Enterprise Console: https://console.cloud.google.com/gemini-enterprise/apps?project=${PROJECT_ID}"
if [[ -n "$WEB_APP_CID" ]]; then
  echo "✅ Gemini Enterprise Web App: https://vertexaisearch.cloud.google.com/home/cid/${WEB_APP_CID}"
fi

echo ""
echo "🎉 Deployment complete!"
