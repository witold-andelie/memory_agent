"""Recall — 持久记忆智能体应用入口。"""
import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles

from . import config, db
from .models import build_chatter, build_embedder
from .routes import router

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")

embedder = build_embedder()
chatter = build_chatter()


@asynccontextmanager
async def lifespan(_: FastAPI):
    db.init_pool()
    logging.getLogger("recall").info(
        "schema ready · provider=%s · db=%s", config.MODEL_PROVIDER, config.DATABASE_URL)
    yield
    db.close_pool()


app = FastAPI(title="Recall", lifespan=lifespan)


@app.get("/healthz")
def healthz():
    """Lambda / ALB 健康检查：确认进程存活且连接池可取连接。"""
    with db.pool.connection() as conn:
        conn.execute("SELECT 1")
    return {"ok": True, "provider": config.MODEL_PROVIDER}


# S3 托管前端时是跨源调用，且 recall_user 是 cookie 会话，
# 必须 allow_credentials + 精确来源。
if config.CORS_ORIGINS:
    app.add_middleware(
        CORSMiddleware,
        allow_origins=config.CORS_ORIGINS,
        allow_credentials=True,
        allow_methods=["GET", "POST", "PATCH", "DELETE", "OPTIONS"],
        allow_headers=["content-type"],
    )

app.include_router(router)

# 挂载必须在路由之后：StaticFiles 挂在 "/" 会吞掉未匹配路径。
if config.SERVE_FRONTEND:
    app.mount("/", StaticFiles(directory=config.FRONTEND_DIR, html=True), name="frontend")

# Lambda 入口不在此处：见 app/lambda_handler.py（模块级 Mangum + 冷启动建池）。
# 此处若再导出一个 handler，会形成两个入口，且每次调用都重建 Mangum。
