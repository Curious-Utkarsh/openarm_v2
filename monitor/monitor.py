#!/usr/bin/env python3
"""Read-only web dashboard for OpenArm: live streams and recorded episodes.

As a dora node (see dataflow.yaml) it shows the live streams. It sends no
outputs, so it cannot move the arms or change what is recorded.

With --offline it only serves the recorded episodes.
"""

import argparse
import collections
import datetime
import json
import os
import pathlib
import re
import threading
import time

import pyarrow as pa
import pyarrow.parquet as pq
import uvicorn
from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse, HTMLResponse, Response

HERE = pathlib.Path(__file__).resolve().parent
HISTORY_SECONDS = 15
PLOT_PERIOD_NS = 40_000_000  # keep 25 plot samples per second and arm stream
RATE_WINDOW = 2.0
ARM_FIELDS = ("qpos", "qvel", "qtorque", "tmos", "trotor")


def to_ns(value):
    """Convert a message timestamp (int ns or datetime) to int ns."""
    if isinstance(value, datetime.datetime):
        return int(value.timestamp() * 1e9)
    return int(value)


def arm_values(value):
    """Turn an arm message (struct or flat joint array) into a dict of lists."""
    if not pa.types.is_struct(value.type):
        return {"qpos": value.to_pylist()}
    row = value[0].as_py()
    if "new_position" in row:
        row["qpos"] = row.pop("new_position")
    return row


class Store:
    """Latest values and short history of every stream."""

    def __init__(self):
        """Start empty."""
        self.lock = threading.Lock()
        self.streams = {}
        self.arms = {}
        self.history = collections.defaultdict(
            lambda: collections.deque(maxlen=HISTORY_SECONDS * 25)
        )
        self.cameras = {}
        self.status = {}
        self.events = collections.deque(maxlen=200)
        self.recording = {"active": False, "episode": None, "since": None}
        self.ker = None
        self.sequence = 0

    def log(self, text):
        """Add a line to the event log."""
        self.events.appendleft({"time": time.time(), "text": text})

    def add(self, name, value, metadata):
        """Record one message of the stream `name`."""
        stamp = metadata.get("observation_timestamp", metadata.get("timestamp"))
        stamp = to_ns(stamp) if stamp is not None else time.time_ns()
        now = time.monotonic()
        with self.lock:
            stream = self.streams.setdefault(
                name,
                {"count": 0, "arrivals": collections.deque(), "stamp": None},
            )
            stream["count"] += 1
            stream["arrivals"].append(now)
            while now - stream["arrivals"][0] > RATE_WINDOW:
                stream["arrivals"].popleft()
            stream["stamp"] = stamp
            stream["latency_ms"] = (time.time_ns() - stamp) / 1e6
            stream["type"] = str(value.type)
            stream["size"] = value.nbytes

            if name.startswith(("action_", "obs_")):
                self._add_arm(name, value, stamp)
            elif name.startswith("camera_"):
                self.cameras[name.removeprefix("camera_")] = (value, dict(metadata))
            elif name.startswith("status_"):
                side, status = name.removeprefix("status_"), value[0].as_py()
                if self.status.get(side) != status:
                    self.log(f"{side} arm: {status}")
                self.status[side] = status
            elif name == "command":
                self._command(value[0].as_py(), metadata)
            elif name == "arm_command":
                self.log(f"arms: {value[0].as_py()}")
            elif name == "ker_metadata":
                self.ker = json.loads(value[0].as_py())
                self.log("KER leader connected")
            elif name.startswith("elevation_"):
                self.arms[name] = {"value": value.to_pylist()}

    def _add_arm(self, name, value, stamp):
        history = self.history[name]
        if history and stamp - history[-1]["stamp"] < PLOT_PERIOD_NS:
            return
        values = arm_values(value)
        self.arms[name] = values
        self.sequence += 1
        sample = {"seq": self.sequence, "stamp": stamp, "t": stamp / 1e9}
        sample.update({key: values[key] for key in ARM_FIELDS if key in values})
        history.append(sample)

    def _command(self, command, metadata):
        if command == "start":
            episode = metadata.get("episode_number", 0)
            self.recording = {"active": True, "episode": episode, "since": time.time()}
            self.log(f"episode {episode}: recording started")
        elif command in ("success", "fail", "cancel"):
            self.log(f"episode {self.recording['episode']}: {command}")
            self.recording["active"] = False
        else:
            self.log(f"command: {command}")

    def snapshot(self, since):
        """Return the current state and the plot samples newer than `since`."""
        now = time.monotonic()
        with self.lock:
            streams = []
            for name, stream in sorted(self.streams.items()):
                arrivals = stream["arrivals"]
                recent = [a for a in arrivals if now - a <= RATE_WINDOW]
                span = recent[-1] - recent[0] if len(recent) > 1 else 0
                streams.append(
                    {
                        "name": name,
                        "count": stream["count"],
                        "rate": (len(recent) - 1) / span if span else 0,
                        "age": now - arrivals[-1],
                        "stamp": stream["stamp"] / 1e9,
                        "latency_ms": stream["latency_ms"],
                        "type": stream["type"],
                        "bytes": stream["size"],
                    }
                )
            return {
                "now": time.time(),
                "sequence": self.sequence,
                "streams": streams,
                "arms": self.arms,
                "history": {
                    name: [s for s in history if s["seq"] > since]
                    for name, history in self.history.items()
                },
                "cameras": sorted(self.cameras),
                "status": self.status,
                "recording": self.recording,
                "ker": self.ker,
                "events": list(self.events),
            }

    def jpeg(self, name):
        """Return the latest image of a camera as JPEG bytes."""
        with self.lock:
            if name not in self.cameras:
                return None
            value, metadata = self.cameras[name]
        data = value.to_numpy(zero_copy_only=False)
        if metadata.get("encoding") in ("jpeg", "jpg"):
            return data.tobytes()
        import cv2

        image = data.reshape((metadata["height"], metadata["width"], 3))
        return cv2.imencode(".jpg", image)[1].tobytes()


def create_app(store, data_directory, info):
    """Build the web application."""
    app = FastAPI()

    def episode_directory(dataset, episode):
        path = (data_directory / dataset / "episodes" / episode).resolve()
        if not path.is_relative_to(data_directory) or not path.is_dir():
            raise HTTPException(404, "No such episode")
        return path

    @app.get("/", response_class=HTMLResponse)
    def root():
        return (HERE / "dashboard.html").read_text(encoding="utf-8")

    @app.get("/api/live")
    def live(since: int = 0):
        return {**info, **store.snapshot(since)}

    @app.get("/camera/{name}.jpg")
    def camera(name: str):
        image = store.jpeg(name)
        if image is None:
            raise HTTPException(404, "No image yet")
        return Response(image, media_type="image/jpeg")

    @app.get("/api/episodes")
    def episodes():
        found = []
        for metadata in sorted(data_directory.glob("*/*/metadata.yaml")):
            dataset = metadata.parent
            results = dict(
                re.findall(
                    r"- id: '(\d+)'\n\s+success: (\w+)",
                    metadata.read_text(encoding="utf-8"),
                )
            )
            for path in sorted(dataset.glob("episodes/*"), key=lambda p: int(p.name)):
                found.append(
                    {
                        "dataset": str(dataset.relative_to(data_directory)),
                        "episode": path.name,
                        "success": results.get(path.name),
                    }
                )
        return found

    @app.get("/api/episode")
    def episode(dataset: str, episode: str):
        root = episode_directory(dataset, episode)
        streams = {}
        for path in sorted(root.glob("*/**/*.parquet")):
            table = pq.read_table(path)
            stamps = table["timestamp"].cast(pa.int64()).to_pylist()
            step = max(1, len(stamps) // 1500)
            duration = (stamps[-1] - stamps[0]) / 1e9 if len(stamps) > 1 else 0
            streams["/".join(path.relative_to(root).parts[:-1])] = {
                "rows": len(stamps),
                "rate": (len(stamps) - 1) / duration if duration else 0,
                "t": [s / 1e9 for s in stamps[::step]],
                "columns": {
                    name: table[name].to_pylist()[::step]
                    for name in table.column_names
                    if name != "timestamp"
                },
            }
        cameras = {}
        for path in sorted(root.glob("cameras/*")):
            if path.is_dir():
                cameras[path.name] = sorted(p.name for p in path.iterdir())
        return {"streams": streams, "cameras": cameras}

    @app.get("/frame")
    def frame(dataset: str, episode: str, camera: str, name: str):
        root = episode_directory(dataset, episode)
        path = (root / "cameras" / camera / name).resolve()
        if not path.is_relative_to(root) or not path.is_file():
            raise HTTPException(404, "No such frame")
        return FileResponse(path, media_type="image/jpeg")

    return app


def run_node(store):
    """Feed the store from dora until the session quits."""
    import dora

    for event in dora.Node():
        if event["type"] == "STOP":
            break
        if event["type"] != "INPUT":
            continue
        try:
            store.add(event["id"], event["value"], event["metadata"])
        except Exception as error:  # A display bug must never stop a session.
            print(f"monitor: cannot show {event['id']}: {error}", flush=True)
        if event["id"] == "command" and event["value"][0].as_py() == "quit":
            break


def main():
    """Serve the dashboard."""
    parser = argparse.ArgumentParser(description="OpenArm dashboard")
    parser.add_argument("--offline", action="store_true", help="Recordings only")
    parser.add_argument(
        "--data",
        default=os.getenv("DATA_DIR", "data"),
        help="Directory holding <leader>-<robot>/<session> datasets",
    )
    parser.add_argument("--host", default=os.getenv("MONITOR_HOST", "127.0.0.1"))
    parser.add_argument(
        "--port", type=int, default=int(os.getenv("MONITOR_PORT", "8001"))
    )
    args = parser.parse_args()

    store = Store()
    directory = os.getenv("DIRECTORY", "")
    info = {
        "offline": args.offline,
        "dataset": "" if args.offline else f"{directory}/{os.getenv('NAME', 'dataset')}",
        "ui_port": int(os.getenv("PORT", "8000")),
    }
    app = create_app(store, pathlib.Path(args.data).resolve(), info)
    config = uvicorn.Config(app, host=args.host, port=args.port, log_level="warning")
    server = uvicorn.Server(config)
    print(f"Dashboard: http://{args.host}:{args.port}/", flush=True)

    if args.offline:
        server.run()
        return
    thread = threading.Thread(target=server.run, daemon=True)
    thread.start()
    run_node(store)
    server.should_exit = True
    thread.join(timeout=3)


if __name__ == "__main__":
    main()
