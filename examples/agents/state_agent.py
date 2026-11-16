# /// script
# requires-python = ">=3.10"
# dependencies = ["ag-ui-protocol>=1.0.0", "fastapi", "uvicorn"]
# ///
"""A scripted AG-UI agent whose chart follows its shared state.

It needs no model.  Asked anything, it draws one surface, a Chart and
a Table bound under /agui/state, where the client mirrors the agent's
AG-UI state.  It then streams the state: a STATE_SNAPSHOT, and a
STATE_DELTA every half second that appends a latency sample per pod
and updates the pods.  The chart and the table follow live; the agent
never sends another render or data update.

    uv run examples/agents/state_agent.py          # serves http://127.0.0.1:8771/

In Emacs:

    M-x a2ui-agui-connect RET http://127.0.0.1:8771/ RET
    M-x a2ui-agui-send RET watch the load test RET
    M-x a2ui-agui-show-state                       # the raw state, live

STEPS (default 40) sets how many samples a run streams.
"""

import asyncio
import json
import math
import os
import random
import uuid

import uvicorn
from fastapi import FastAPI, Request
from fastapi.responses import StreamingResponse

from ag_ui.core import (
    PROTOCOL_VERSION,
    RunAgentInput,
    RunFinishedEvent,
    RunStartedEvent,
    StateDeltaEvent,
    StateSnapshotEvent,
    TextMessageContentEvent,
    TextMessageEndEvent,
    TextMessageStartEvent,
    ToolCallArgsEvent,
    ToolCallEndEvent,
    ToolCallStartEvent,
)
from ag_ui.encoder import EventEncoder

app = FastAPI(title="a2ui.el shared state agent")

SURFACE = "load_test"
PODS = ["pod-a", "pod-b", "pod-c"]
STEPS = int(os.environ.get("STEPS", "40"))
INTERVAL = 0.5
OBJECTIVE = 250

COMPONENTS = [
    {"id": "root", "component": "Column", "children": ["title", "about", "latency", "pods"]},
    {"id": "title", "component": "Text", "variant": "h3", "text": "Load test: checkout-api"},
    {"id": "about", "component": "Text", "variant": "caption",
     "text": "Bound to /agui/state: the agent only streams STATE_DELTA."},
    {"id": "latency", "component": "Chart", "title": "p95 latency (ms)",
     "data": {"path": "/agui/state/latency"},
     "spec": {"layer": [
         {"mark": {"type": "line", "point": True},
          "encoding": {"x": {"field": "t", "type": "quantitative", "title": "Seconds"},
                       "y": {"field": "ms", "type": "quantitative", "title": "ms"},
                       "color": {"field": "pod", "type": "nominal"}}},
         {"mark": {"type": "rule", "color": "error"},
          "encoding": {"y": {"datum": OBJECTIVE}}}]}},
    {"id": "pods", "component": "Table", "rows": {"path": "/agui/state/pods"},
     "columns": [{"label": "Pod", "key": "name"},
                 {"label": "p95 ms", "key": "ms", "align": "right"},
                 {"label": "Status", "key": "status", "toneKey": "tone"}]},
]


def say(encoder, text):
    mid = str(uuid.uuid4())
    yield encoder.encode(TextMessageStartEvent(message_id=mid, role="assistant"))
    yield encoder.encode(TextMessageContentEvent(message_id=mid, delta=text))
    yield encoder.encode(TextMessageEndEvent(message_id=mid))


def render(encoder):
    call_id = "call_" + uuid.uuid4().hex[:12]
    yield encoder.encode(ToolCallStartEvent(tool_call_id=call_id, tool_call_name="render_a2ui",
                                            parent_message_id=str(uuid.uuid4())))
    yield encoder.encode(ToolCallArgsEvent(tool_call_id=call_id, delta=json.dumps(
        {"surfaceId": SURFACE, "components": COMPONENTS})))
    yield encoder.encode(ToolCallEndEvent(tool_call_id=call_id))


def sample(pod, step):
    """p95 latency of POD at STEP: pod-b's cache fills halfway through."""
    base = {"pod-a": 120, "pod-b": 135, "pod-c": 110}[pod]
    ms = base + 15 * math.sin(step / 3 + len(pod)) + random.uniform(-8, 8)
    if pod == "pod-b" and step > STEPS // 2:
        ms += (step - STEPS // 2) * 12
    return round(ms)


def pod_row(pod, ms):
    slow = ms > OBJECTIVE
    return {"name": pod, "ms": ms, "status": "over objective" if slow else "ok",
            "tone": "error" if slow else "success"}


async def respond(data: RunAgentInput, encoder: EventEncoder):
    yield encoder.encode(RunStartedEvent(thread_id=data.thread_id, run_id=data.run_id,
                                         protocol_version=PROTOCOL_VERSION))
    for frame in say(encoder, "Starting the load test; the chart follows my state."):
        yield frame
    for frame in render(encoder):
        yield frame
    yield encoder.encode(StateSnapshotEvent(snapshot={
        "phase": "running", "step": 0, "objective": OBJECTIVE,
        "latency": [], "pods": [pod_row(p, 0) for p in PODS]}))
    for step in range(1, STEPS + 1):
        await asyncio.sleep(INTERVAL)
        t = round(step * INTERVAL, 1)
        delta = [{"op": "replace", "path": "/step", "value": step}]
        for i, pod in enumerate(PODS):
            ms = sample(pod, step)
            delta.append({"op": "add", "path": "/latency/-", "value": {"t": t, "pod": pod, "ms": ms}})
            delta.append({"op": "replace", "path": f"/pods/{i}", "value": pod_row(pod, ms)})
        yield encoder.encode(StateDeltaEvent(delta=delta))
    yield encoder.encode(StateDeltaEvent(delta=[{"op": "replace", "path": "/phase", "value": "done"}]))
    for frame in say(encoder, "Done: pod-b's latency climbed past the objective halfway through."):
        yield frame
    yield encoder.encode(RunFinishedEvent(thread_id=data.thread_id, run_id=data.run_id))


@app.post("/")
async def agent(data: RunAgentInput, request: Request):
    encoder = EventEncoder(accept=request.headers.get("accept"))
    return StreamingResponse(respond(data, encoder), media_type=encoder.get_content_type())


if __name__ == "__main__":
    uvicorn.run(app, host="127.0.0.1", port=int(os.environ.get("PORT", "8771")))
