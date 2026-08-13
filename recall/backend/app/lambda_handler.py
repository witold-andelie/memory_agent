"""AWS Lambda 入口（infra_v2 SD3 · P13：Lambda -> API 承载）。

部署形态：前端静态资源在 S3，本模块只承载 /api/*。

关于 SSE 的实测约束（重要，勿当作已解决）：
  · Mangum 走 API Gateway / ALB 时会缓冲整个响应体后一次性返回，
    因此 POST /api/messages 的 token 流会退化为"等全部生成完再一次吐出"，
    功能正确但失去逐字效果。
  · 要保留真流式，需用 Lambda Function URL + InvokeMode=RESPONSE_STREAM，
    该模式不经 Mangum 的 ASGI 桥，需另写 awslambdaric 流式适配。
  · 本文件选择前者（简单、可用），把该退化显式记录在此而非隐藏。

冷启动：模块级建连接池，让容器复用；DB 初始化放在 lifespan 之外手动触发，
因为 Mangum 的 lifespan="auto" 在部分事件源下不会执行启动钩子。
"""
import logging
import os

os.environ.setdefault("SERVE_FRONTEND", "0")  # 静态资源由 S3 提供

from mangum import Mangum  # noqa: E402

from . import db  # noqa: E402
from .main import app  # noqa: E402

log = logging.getLogger("recall.lambda")

# 容器级一次性初始化：init_pool() 内含 bootstrap_schema()，幂等。
# 失败不在导入期抛出，否则整个容器不可用且 CloudWatch 只留一行 import error。
try:
    db.init_pool()
except Exception as exc:  # noqa: BLE001
    log.exception("pool init failed at cold start: %s", exc)

# lifespan="off"：启动/关闭已在上方手动接管，避免每次调用重复 bootstrap。
handler = Mangum(app, lifespan="off")
