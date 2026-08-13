# infra_v2 SD3 · P13：FastAPI -> AWS Lambda（容器镜像）
# psycopg[binary] 自带 libpq wheel，无需在镜像内装 postgres 客户端库。
FROM public.ecr.aws/lambda/python:3.12

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app/ ${LAMBDA_TASK_ROOT}/app/

# 静态资源发布到 S3，Lambda 内不挂 StaticFiles（否则冷启动会去找不存在的目录）
ENV SERVE_FRONTEND=0

CMD ["app.lambda_handler.handler"]
