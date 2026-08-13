"""模型提供方：embeddings + chat，支持 mock / OpenAI 兼容 / Bedrock。"""
import hashlib
import json
import math
import re
from collections.abc import AsyncIterator
from typing import Protocol

import httpx

from . import config


class Embedder(Protocol):
    async def embed(self, texts: list[str]) -> list[list[float]]: ...


class Chatter(Protocol):
    async def stream(self, system: str, messages: list[dict]) -> AsyncIterator[str]: ...

    async def complete_json(self, system: str, user: str) -> dict: ...


# ---------------------------------------------------------------- mock -----
class MockEmbedder:
    """确定性伪嵌入：文本哈希驱动，保证管线离线可跑（语义近似由关键词路兜底）。"""

    async def embed(self, texts: list[str]) -> list[list[float]]:
        out = []
        for t in texts:
            vec = []
            for i in range(config.EMBED_DIM):
                h = hashlib.sha256(f"{t}:{i}".encode()).digest()[:2]
                vec.append(int.from_bytes(h, "big") / 2**16)
            norm = math.sqrt(sum(v * v for v in vec)) or 1.0
            out.append([v / norm for v in vec])
        return out


class MockChatter:
    async def stream(self, system: str, messages: list[dict]) -> AsyncIterator[str]:
        memories = system.rsplit("<memories>", 1)[1].split("</memories>")[0].strip() \
            if "<memories>" in system else ""
        last = messages[-1]["content"] if messages else ""
        if memories and memories != "(none)":
            reply = f"(recalled from memory) About \"{last}\", here's what I remember: {memories[:200]}"
        else:
            reply = f"Got it: \"{last}\". I don't have related memories yet, but I'll try to remember key facts after this turn."
        for ch in reply:
            yield ch

    async def complete_json(self, system: str, user: str) -> dict:
        lines = user.splitlines()
        user_line = next((l.removeprefix("user: ").strip() for l in lines
                          if l.startswith("user: ")), "")
        items = []
        lowered = user_line.lower()
        for keyword, kind in (("prefer", "preference"), ("like", "preference"),
                              ("working on", "task_state"), ("planning", "task_state"),
                              ("i am", "fact"), ("i live", "fact")):
            if keyword in lowered:
                items.append({"kind": kind, "content": user_line, "confidence": 0.6})
                break
        # 采纳判定的离线近似：命中记忆与本轮提问有实词重叠即视为被引用
        words = {w for w in re.findall(r"\w{3,}", lowered)}
        used = [
            int(m.group(1))
            for line in lines
            if (m := re.match(r"\[(\d+)\]\s*(.*)", line.strip()))
            and words & set(re.findall(r"\w{3,}", m.group(2).lower()))
        ]
        return {"memories": items, "used": used}


# ---------------------------------------------------------------- openai ---
class OpenAICompat:
    def __init__(self) -> None:
        self.client = httpx.AsyncClient(
            base_url=config.OPENAI_BASE_URL,
            headers={"Authorization": f"Bearer {config.OPENAI_API_KEY}"},
            timeout=60,
        )

    async def embed(self, texts: list[str]) -> list[list[float]]:
        r = await self.client.post(
            "/embeddings",
            json={"model": config.EMBED_MODEL, "input": texts,
                  "dimensions": config.EMBED_DIM},
        )
        r.raise_for_status()
        data = r.json()["data"]
        return [d["embedding"] for d in sorted(data, key=lambda x: x["index"])]

    async def stream(self, system: str, messages: list[dict]) -> AsyncIterator[str]:
        payload = {
            "model": config.CHAT_MODEL,
            "stream": True,
            "messages": [{"role": "system", "content": system}, *messages],
        }
        async with self.client.stream("POST", "/chat/completions", json=payload) as r:
            r.raise_for_status()
            async for line in r.aiter_lines():
                if not line.startswith("data:"):
                    continue
                chunk = line[5:].strip()
                if chunk == "[DONE]":
                    break
                delta = json.loads(chunk)["choices"][0].get("delta", {})
                if delta.get("content"):
                    yield delta["content"]

    async def complete_json(self, system: str, user: str) -> dict:
        r = await self.client.post("/chat/completions", json={
            "model": config.CHAT_MODEL,
            "response_format": {"type": "json_object"},
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user},
            ],
        })
        r.raise_for_status()
        return json.loads(r.json()["choices"][0]["message"]["content"])


# --------------------------------------------------------------- bedrock ---
class Bedrock:
    """Amazon Bedrock：Converse 流式对话 + Titan V2 嵌入（1024-d，对齐 schema）。"""

    def __init__(self) -> None:
        import boto3  # 延迟导入，未装 boto3 时不影响其他 provider
        self.client = boto3.client("bedrock-runtime", region_name=config.BEDROCK_REGION)

    async def embed(self, texts: list[str]) -> list[list[float]]:
        out = []
        for t in texts:
            r = self.client.invoke_model(
                modelId=config.BEDROCK_EMBED_MODEL,
                body=json.dumps({"inputText": t, "dimensions": config.EMBED_DIM}),
            )
            out.append(json.loads(r["body"].read())["embedding"])
        return out

    async def stream(self, system: str, messages: list[dict]) -> AsyncIterator[str]:
        resp = self.client.converse_stream(
            modelId=config.BEDROCK_CHAT_MODEL,
            system=[{"text": system}],
            messages=messages,
        )
        for event in resp["stream"]:
            if "contentBlockDelta" in event:
                yield event["contentBlockDelta"]["delta"].get("text", "")

    async def complete_json(self, system: str, user: str) -> dict:
        resp = self.client.converse(
            modelId=config.BEDROCK_CHAT_MODEL,
            system=[{"text": system + " 只输出 JSON。"}],
            messages=[{"role": "user", "content": [{"text": user}]}],
        )
        text = resp["output"]["message"]["content"][0]["text"]
        return json.loads(text[text.find("{"): text.rfind("}") + 1])


def build_embedder() -> Embedder:
    if config.MODEL_PROVIDER == "openai":
        return OpenAICompat()
    if config.MODEL_PROVIDER == "bedrock":
        return Bedrock()
    return MockEmbedder()


def build_chatter() -> Chatter:
    if config.MODEL_PROVIDER == "openai":
        return OpenAICompat()
    if config.MODEL_PROVIDER == "bedrock":
        return Bedrock()
    return MockChatter()
