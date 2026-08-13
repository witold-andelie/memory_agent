#!/usr/bin/env bash
# ============================================================================
# infra_v2 SD3 · P13/P14 部署脚本
#
#   P13  FastAPI -> AWS Lambda（容器镜像，Mangum 适配） + frontend/ -> S3 静态站点
#   P14  ccloud CLI provision CockroachDB Cloud，输出连接串
#
# 用法：
#   ./deploy.sh schema     仅对已有集群应用 schema_v2 + 视图 + MCP 角色
#   ./deploy.sh frontend   仅发布静态资源到 S3
#   ./deploy.sh backend    仅构建并推送 Lambda 镜像
#   ./deploy.sh all        provision + schema + backend + frontend
#
# 必需环境变量（backend/frontend）：
#   AWS_REGION  S3_BUCKET  LAMBDA_FUNCTION  ECR_REPO  API_BASE_URL
# schema 额外需要： DATABASE_URL
# ============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CMD="${1:-all}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
need() { command -v "$1" >/dev/null || { echo "missing required tool: $1" >&2; exit 1; }; }
var()  { [[ -n "${!1:-}" ]] || { echo "missing required env var: $1" >&2; exit 1; }; }

# ---------------------------------------------------------------- P14 ------
# CockroachDB Cloud 集群。已存在则复用，不重复创建。
provision_db() {
  need ccloud
  var CLUSTER_NAME
  log "P14 provisioning CockroachDB Cloud cluster: $CLUSTER_NAME"

  if ccloud cluster list --output json | grep -q "\"name\": *\"$CLUSTER_NAME\""; then
    log "cluster already exists, reusing"
  else
    ccloud cluster create serverless "$CLUSTER_NAME" \
      --cloud aws --region "${AWS_REGION:-us-east-1}"
  fi

  # 连接串交由运维注入 Lambda，不落盘、不打印明文密码
  log "fetch connection string with:"
  echo "    ccloud cluster sql \"$CLUSTER_NAME\" --print-connection-string"
}

# ---------------------------------------------------------------- schema ---
# schema_v2 由应用启动时 bootstrap 幂等应用；视图与 MCP 角色是运维动作，
# 必须显式执行（analytics_views.sql 是 AnalyticsViews 对象的唯一来源）。
apply_schema() {
  need psql
  var DATABASE_URL
  # schema_v2.sql 含 AnalyticsViews 的 10 个 v_* 视图定义。
  # 注意：CREATE VECTOR INDEX 仅 Cloud/Enterprise 支持，core 版报
  # feature_not_supported。因此不能用 ON_ERROR_STOP=1（会在向量索引处中断，
  # 连带跳过后面的去重索引与视图），改为容错执行 + 事后硬校验关键对象。
  log "applying schema_v2.sql (tables + AnalyticsViews)"
  local out; out="$(mktemp)"
  psql "$DATABASE_URL" -f "$ROOT/schema_v2.sql" >"$out" 2>&1 || true

  # 重复应用时的良性报错：CRDB 无 DO 块，表达式唯一索引/外键 ALTER 无法写成
  # 条件式，只能容错重跑。向量索引在 core 版永久不支持，同样良性。
  local benign='already exists|duplicate constraint name|VECTOR indexes are not yet supported'
  local unexpected
  unexpected="$(grep -E '^psql:.*(ERROR|FATAL)' "$out" | grep -vE "$benign" || true)"
  local nbenign; nbenign="$(grep -cE "^psql:.*ERROR.*($benign)" "$out" || true)"
  [[ "$nbenign" -gt 0 ]] && echo "  ($nbenign benign re-apply/unsupported-feature notices suppressed)"
  if [[ -n "$unexpected" ]]; then
    echo "  UNEXPECTED schema errors:" >&2; echo "$unexpected" >&2
    rm -f "$out"; exit 1
  fi
  rm -f "$out"

  log "verifying critical objects"
  local missing=0
  # 去重索引：ON CONFLICT DO NOTHING 的唯一依赖，缺失则 P7 SKIP 分支失效
  if [[ "$(psql "$DATABASE_URL" -Atc \
      "SELECT count(*) FROM information_schema.statistics WHERE index_name='uq_mem_dedup'")" == "0" ]]; then
    echo "  FATAL: uq_mem_dedup missing — dedup (P7 SKIP) would silently never fire" >&2
    missing=1
  else
    echo "  OK  uq_mem_dedup"
  fi
  # AnalyticsViews：MCP 只读角色只被授权到视图，缺失则 P15/P16 无数据可读
  local nviews
  nviews="$(psql "$DATABASE_URL" -Atc \
    "SELECT count(*) FROM information_schema.views WHERE table_schema='public' AND table_name LIKE 'v\\_%'")"
  if [[ "$nviews" -lt 10 ]]; then
    echo "  FATAL: only $nviews/10 analytics views present" >&2
    missing=1
  else
    echo "  OK  $nviews analytics views"
  fi
  # 向量索引缺失可降级（顺序扫描），仅告警
  if [[ "$(psql "$DATABASE_URL" -Atc \
      "SELECT count(*) FROM information_schema.statistics WHERE index_name='idx_mem_vec'")" == "0" ]]; then
    echo "  WARN: idx_mem_vec absent (core build?) — ANN degrades to scan, functionally OK"
  else
    echo "  OK  idx_mem_vec"
  fi
  [[ "$missing" -eq 0 ]] || { echo "schema verification failed" >&2; exit 1; }

  log "applying mcp_readonly_role.sql (P15/P16 authz boundary)"
  psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f "$ROOT/mcp_readonly_role.sql" >/dev/null
}

# ---------------------------------------------------------------- P13 API --
backend() {
  need docker; need aws
  var AWS_REGION; var ECR_REPO; var LAMBDA_FUNCTION
  local tag="${IMAGE_TAG:-$(date +%Y%m%d%H%M%S)}"
  local registry; registry="$(aws sts get-caller-identity --query Account --output text)"
  local uri="${registry}.dkr.ecr.${AWS_REGION}.amazonaws.com/${ECR_REPO}:${tag}"

  log "P13 building Lambda image $uri"
  aws ecr get-login-password --region "$AWS_REGION" \
    | docker login --username AWS --password-stdin "${registry}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  docker build --platform linux/amd64 -t "$uri" "$ROOT/recall/backend"
  docker push "$uri"

  log "updating function code"
  aws lambda update-function-code \
    --function-name "$LAMBDA_FUNCTION" --image-uri "$uri" --region "$AWS_REGION" >/dev/null
  aws lambda wait function-updated --function-name "$LAMBDA_FUNCTION" --region "$AWS_REGION"
  log "backend deployed: $uri"
}

# ---------------------------------------------------------------- P13 S3 ---
frontend() {
  need aws
  var S3_BUCKET; var API_BASE_URL
  local src="$ROOT/recall/frontend"
  local stage; stage="$(mktemp -d)"
  trap 'rm -rf "$stage"' RETURN

  cp "$src"/index.html "$src"/app.js "$src"/style.css "$stage/"

  # 注入 API 基址：静态资源与 API 不同源，app.js 读 window.RECALL_API_BASE
  printf 'window.RECALL_API_BASE = "%s";\n' "$API_BASE_URL" > "$stage/config.js"
  # config.js 必须在 app.js 之前加载
  perl -pi -e 's{<script src="app\.js"></script>}{<script src="config.js"></script>\n<script src="app.js"></script>}' \
    "$stage/index.html"
  grep -q 'config.js' "$stage/index.html" || { echo "failed to inject config.js" >&2; exit 1; }

  log "P13 publishing frontend to s3://$S3_BUCKET"
  # 带哈希的静态资源可长缓存；此处无哈希，故 index.html/config.js 不缓存
  aws s3 sync "$stage/" "s3://$S3_BUCKET/" --delete \
    --exclude index.html --exclude config.js --cache-control "public,max-age=3600"
  aws s3 cp "$stage/index.html" "s3://$S3_BUCKET/index.html" --cache-control "no-cache"
  aws s3 cp "$stage/config.js"  "s3://$S3_BUCKET/config.js"  --cache-control "no-cache"

  if [[ -n "${CLOUDFRONT_DISTRIBUTION_ID:-}" ]]; then
    log "invalidating CloudFront"
    aws cloudfront create-invalidation \
      --distribution-id "$CLOUDFRONT_DISTRIBUTION_ID" --paths '/*' >/dev/null
  fi
  log "frontend published"
}

case "$CMD" in
  provision) provision_db ;;
  schema)    apply_schema ;;
  backend)   backend ;;
  frontend)  frontend ;;
  all)       provision_db; apply_schema; backend; frontend ;;
  *) echo "usage: $0 {provision|schema|backend|frontend|all}" >&2; exit 1 ;;
esac
log "done: $CMD"
