import os
from pathlib import Path

from dotenv import load_dotenv

BASE_DIR = Path(__file__).resolve().parent
PROJECT_ROOT = BASE_DIR.parents[2]

load_dotenv(BASE_DIR.parent / ".env")

DATABASE_URL = os.getenv(
    "DATABASE_URL", "postgresql://root@localhost:26257/recall?sslmode=disable"
)
SCHEMA_FILE = PROJECT_ROOT / "schema_v2.sql"
FRONTEND_DIR = BASE_DIR.parents[1] / "frontend"

MODEL_PROVIDER = os.getenv("MODEL_PROVIDER", "mock")  # mock | openai | bedrock

OPENAI_BASE_URL = os.getenv("OPENAI_BASE_URL", "https://api.openai.com/v1")
OPENAI_API_KEY = os.getenv("OPENAI_API_KEY", "")
CHAT_MODEL = os.getenv("CHAT_MODEL", "gpt-4o-mini")
EMBED_MODEL = os.getenv("EMBED_MODEL", "text-embedding-3-small")
EMBED_DIM = int(os.getenv("EMBED_DIM", "1024"))

BEDROCK_REGION = os.getenv("BEDROCK_REGION", "us-east-1")
BEDROCK_CHAT_MODEL = os.getenv("BEDROCK_CHAT_MODEL", "anthropic.claude-3-5-sonnet-20240620-v1:0")
BEDROCK_EMBED_MODEL = os.getenv("BEDROCK_EMBED_MODEL", "amazon.titan-embed-text-v2:0")

RECALL_TOP_K = int(os.getenv("RECALL_TOP_K", "5"))
RECALL_ALPHA = float(os.getenv("RECALL_ALPHA", "0.6"))
SUPERSEDE_DISTANCE = float(os.getenv("SUPERSEDE_DISTANCE", "0.15"))
RECENT_MESSAGES = int(os.getenv("RECENT_MESSAGES", "6"))

# --- 部署形态（infra_v2 SD3 · P13）-----------------------------------------
# 本地：FastAPI 同源托管 frontend/（SERVE_FRONTEND=1）。
# Lambda + S3：静态资源在 S3，API 独立域，需要 CORS 且不挂 StaticFiles。
SERVE_FRONTEND = os.getenv("SERVE_FRONTEND", "1") == "1"
# 逗号分隔的允许来源（S3 站点端点或 CloudFront 域名）。跨源携带 cookie
# 要求精确来源，不能用 "*"。
CORS_ORIGINS = [o.strip() for o in os.getenv("CORS_ORIGINS", "").split(",") if o.strip()]

# 会话 cookie 策略随部署形态变化：同源用 lax；跨源（S3 前端 + Lambda API）
# 浏览器只在 SameSite=None 且 Secure 时才发送 cookie，两者必须同时开启。
COOKIE_CROSS_SITE = bool(CORS_ORIGINS) and not SERVE_FRONTEND
COOKIE_SAMESITE = "none" if COOKIE_CROSS_SITE else "lax"
COOKIE_SECURE = COOKIE_CROSS_SITE
