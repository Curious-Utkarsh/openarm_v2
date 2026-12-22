#!/usr/bin/env python3
"""Convert an OpenArm dataset to MCAP, one file per episode.

MCAP keeps the recording as it is: every message has its original timestamp
and stream rate (asynchronous), with no smoothing or resampling. Open the
files in Foxglove (https://foxglove.dev) to scrub cameras and plot joints.

    .venv-convert/bin/python tools/openarm_to_mcap.py <dataset> <output-dir>

Topics, all JSON-encoded:
    /arms/<side>/action       leader target   {timestamp, name[], position[]}
    /arms/<side>/obs          follower state  {..., position[], velocity[], effort[]}
    /lifter/action, /lifter/obs                (only if recorded)
    /cameras/<name>           foxglove.CompressedImage (JPEG)
Metadata record "episode": task, success, operator, location, dataset path.
"""

import argparse
import base64
import json
import pathlib
from collections.abc import Mapping

import numpy as np
import openarm_dataset
from mcap.writer import Writer

JOINTS = [f"joint{i}" for i in range(1, 8)] + ["gripper"]
# Dataset attribute -> field of the JointState-like message.
FIELDS = {"qpos": "position", "qvel": "velocity", "qtorque": "effort"}

TIME = {
    "type": "object",
    "properties": {"sec": {"type": "integer"}, "nsec": {"type": "integer"}},
}
JOINT_SCHEMA = {
    "type": "object",
    "title": "openarm.JointState",
    "properties": {
        "timestamp": TIME,
        "name": {"type": "array", "items": {"type": "string"}},
        **{
            field: {"type": "array", "items": {"type": "number"}}
            for field in FIELDS.values()
        },
        "pose": {"type": "array", "items": {"type": "number"}},
    },
}
IMAGE_SCHEMA = {
    "type": "object",
    "title": "foxglove.CompressedImage",
    "properties": {
        "timestamp": TIME,
        "frame_id": {"type": "string"},
        "data": {"type": "string", "contentEncoding": "base64"},
        "format": {"type": "string"},
    },
}


def stamp(ns):
    """Split nanoseconds into the {sec, nsec} form Foxglove expects."""
    return {"sec": int(ns // 1_000_000_000), "nsec": int(ns % 1_000_000_000)}


def frame_ns(frame):
    """Exact frame time: the file name is the nanosecond timestamp."""
    stem = pathlib.PurePath(str(frame.path)).stem
    return int(stem) if stem.isdigit() else int(round(frame.timestamp * 1e9))


def jpeg_bytes(frame):
    """Raw JPEG bytes of a frame, from a file or from inside a tar archive."""
    for reader in ("read_bytes", "_read_bytes"):
        if hasattr(frame, reader):
            return getattr(frame, reader)()
    return pathlib.Path(frame.path).read_bytes()


def joint_messages(streams, prefix):
    """Yield (topic, ns, message) for the arm streams of obs or action.

    `streams` maps e.g. "arms/right/qpos" to a DataFrame indexed by time.
    The attributes of one arm share timestamps, so they form one message.
    """
    arms = {}
    for key, frame in streams.items():
        parts = key.split("/")
        if parts[0] == "arms":
            arms.setdefault(parts[1], {})[parts[2]] = frame
        elif parts[0] == "lifter":
            times = frame.index.asi8
            for ns, row in zip(times, frame.to_numpy(dtype=float)):
                yield (f"/lifter/{prefix}", int(ns), {
                    "timestamp": stamp(ns), "name": ["elevation"],
                    "position": row.tolist(),
                })
    for side, attributes in arms.items():
        times = next(iter(attributes.values())).index.asi8
        values = {a: f.to_numpy(dtype=float) for a, f in attributes.items()}
        for i, ns in enumerate(times):
            message = {"timestamp": stamp(ns), "name": JOINTS}
            for attribute, array in values.items():
                row = array[i] if i < len(array) else np.full(8, np.nan)
                message[FIELDS.get(attribute, attribute)] = row.tolist()
            yield (f"/arms/{side}/{prefix}", int(ns), message)


def convert_episode(dataset, episode, path, info):
    """Write one episode to `path`."""
    messages = []
    messages += joint_messages(dataset.load_obs(episode, cutoff=0), "obs")
    messages += joint_messages(dataset.load_action(episode, cutoff=0), "action")
    cameras = dataset.load_cameras(episode)

    with open(path, "wb") as stream:
        writer = Writer(stream)
        writer.start(profile="", library="openarm_to_mcap")
        joint_schema = writer.register_schema(
            "openarm.JointState", "jsonschema", json.dumps(JOINT_SCHEMA).encode()
        )
        image_schema = writer.register_schema(
            "foxglove.CompressedImage", "jsonschema", json.dumps(IMAGE_SCHEMA).encode()
        )
        channels = {}

        def channel(topic, schema):
            if topic not in channels:
                channels[topic] = writer.register_channel(topic, "json", schema)
            return channels[topic]

        # Interleave joints and camera frames in time order. Frames are read
        # only when written, so memory stays small.
        records = [(ns, 0, topic, message) for topic, ns, message in messages]
        for name, camera in cameras.items():
            records += [(frame_ns(f), 1, f"/cameras/{name}", (name, f))
                        for f in camera.frames()]
        records.sort(key=lambda record: (record[0], record[1]))
        counts = {}
        for ns, is_image, topic, payload in records:
            if is_image:
                name, frame = payload
                payload = {
                    "timestamp": stamp(ns), "frame_id": name, "format": "jpeg",
                    "data": base64.b64encode(jpeg_bytes(frame)).decode(),
                }
            writer.add_message(
                channel(topic, image_schema if is_image else joint_schema),
                log_time=ns, publish_time=ns, data=json.dumps(payload).encode(),
            )
            counts[topic] = counts.get(topic, 0) + 1
        writer.add_metadata("episode", {k: str(v) for k, v in info.items()})
        writer.finish()
    return counts


def field(record, name):
    """Read a field of an episode or task record (a mapping or an object)."""
    return record[name] if isinstance(record, Mapping) else getattr(record, name)


def main():
    """Convert every episode of a dataset."""
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("dataset", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    args = parser.parse_args()

    dataset = openarm_dataset.Dataset(str(args.dataset))
    meta = dataset.meta
    tasks = meta.tasks
    args.output.mkdir(parents=True, exist_ok=True)
    for episode in meta.episodes:
        episode_id = field(episode, "id")
        task = tasks[field(episode, "task_index")]
        info = {
            "dataset": args.dataset.resolve(),
            "episode": episode_id,
            "success": field(episode, "success"),
            "task": field(task, "prompt"),
            "operator": meta.data.get("operator", ""),
            "location": meta.data.get("location", ""),
        }
        path = args.output / f"episode_{episode_id}.mcap"
        counts = convert_episode(dataset, episode, path, info)
        size = path.stat().st_size / 1e6
        print(f"{path}  {size:.0f} MB  " + "  ".join(f"{t}={n}" for t, n in counts.items()))


if __name__ == "__main__":
    main()
