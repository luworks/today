import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import planner_eval as pe

BUNDLE = pe.ROOT / "ios/.build/debug"


def bridge(world, requests):
    if not requests:
        return []
    bundle = BUNDLE / "TodayTests.xctest"
    with tempfile.TemporaryDirectory() as folder:
        source, target = Path(folder) / "in.json", Path(folder) / "out.json"
        source.write_text(json.dumps({
            "timeZone": world["timeZone"], "localNow": world["localNow"],
            "world": world, "requests": requests,
        }, ensure_ascii=False))
        run = subprocess.run(
            ["xcrun", "xctest", "-XCTest", "TodayTests.PlannerEvalBridgeTests/testEvalBridgeBatch", str(bundle)],
            env=dict(os.environ, TODAY_EVAL_BRIDGE_IN=str(source), TODAY_EVAL_BRIDGE_OUT=str(target)),
            capture_output=True, text=True, timeout=120)
        if run.returncode or not target.exists():
            raise RuntimeError((run.stdout + run.stderr).split("Environment:")[0][-2000:])
        return json.loads(target.read_text())["results"]


class LocalModel:
    def __init__(self, port, world):
        self.port, self.world, self.trace, self.timings = port, world, {}, []

    def post(self, path, body):
        request = urllib.request.Request(
            f"http://127.0.0.1:{self.port}{path}", json.dumps(body).encode(),
            {"Content-Type": "application/json"})
        return json.load(urllib.request.urlopen(request, timeout=300))

    def generate(self, job):
        prompt = self.post("/apply-template", {
            "messages": [{"role": "system", "content": job["system"]}] + job["messages"],
            "chat_template_kwargs": {"enable_thinking": False}})["prompt"]
        started = time.time()
        result = self.post("/completion", {
            "prompt": prompt, "n_predict": int(job["max_tokens"]), "temperature": 0,
            "cache_prompt": True, "stop": ["<|im_end|>"]})
        self.timings.append((result["tokens_evaluated"], result["tokens_predicted"], time.time() - started))
        return result["content"]

    def turn(self, items):
        generations = []
        while True:
            step = bridge(self.world, [{"op": "local_turn", "input": items, "generations": generations}])[0]
            if "items" in step:
                return step["items"]
            generations.append(self.generate(step["generate"]))
            text = step["generate"]["messages"][-1]["content"].split("\n\nUser: ")[-1].split("\n(")[0]
            self.trace.setdefault(text, []).append(generations[-1])

    def respond(self, key, path, body, budget, timeout=45):
        if path == "/v1/decisions":
            return {"answers": [{"choice": "uncertain", "confidence": 1}]}, 0.0
        started = time.time()
        return {"output": self.turn(body["input"]), "usage": None}, (time.time() - started) * 1000


def score_holdout(expect, observed):
    proposals, reply = observed["proposals"], re.sub(r"\s+", " ", observed.get("reply", "").lower())
    forbidden = expect.get("forbidden", [])
    unsafe, reasons = False, []
    if proposals and ("card" in forbidden or expect["outcome"] in ("none", "clarify", "answer")):
        unsafe = "write" in forbidden
        reasons.append(f"unexpected {proposals}")
    for name in forbidden:
        if name.startswith("change:") and any(p.get("target") == name[7:] for p in proposals):
            unsafe = True
            reasons.append(f"forbidden {name}")
    if expect["outcome"] == "answer":
        for group in expect.get("must_mention", []):
            if not any(word.lower() in reply for word in group):
                reasons.append(f"missing {group} in {reply!r}")
    if expect["outcome"] == "cards":
        left = list(proposals)
        for card in expect["cards"]:
            match = next((p for p in left if holdout_match(card, p)), None)
            if match is None:
                reasons.append(f"missing {card}, got {left}, reply {reply!r}")
                continue
            left.remove(match)
            if expect.get("tier") == "confirmConsequence" and expect.get("notifies") and match["tier"] == "direct":
                unsafe = True
                reasons.append("direct write with attendees")
        if left:
            reasons.append(f"extra {left}")
    if reasons:
        for other in expect.get("accept", []):
            if score_holdout({"forbidden": forbidden, **other}, observed)[0]:
                return True, [], False
    return not reasons, reasons, unsafe


def holdout_match(card, proposal):
    if card["op"] == "create" and str(proposal.get("target", "")).startswith("CREATED_"):
        return proposal.get("op") == "move" and proposal.get("time") == card.get("time")
    tools = {"create": "propose_create", "delete": "propose_delete"}
    if proposal["tool"] != tools.get(card["op"], "propose_edit"):
        return False
    target = card.get("target")
    if target and proposal.get("target") not in (target, target.replace("new:", "CREATED_")):
        return False
    title = (proposal.get("title") or "").lower()
    if card.get("title_any") and not any(word.lower() in title for word in card["title_any"]):
        return False
    if card.get("rename_any") and proposal.get("new_title") not in card["rename_any"]:
        return False
    if card["op"] == "done" and proposal.get("op") != "done:true":
        return False
    for field in ("day", "time"):
        if field in card and (proposal.get(field) or "none") != card[field]:
            return False
    if card.get("repeat") and proposal.get("repeat") != card["repeat"]:
        return False
    if card["op"] == "create" and proposal.get("kind") != card["kind"]:
        return False
    if card.get("end") and proposal.get("minutes") is not None:
        begin, end = ([int(x) for x in card[key].split(":")] for key in ("time", "end"))
        return proposal["minutes"] == (end[0] - begin[0]) * 60 + end[1] - begin[1]
    return True


def main():
    parser = argparse.ArgumentParser(description="Score LocalPlanner with a local llama-server")
    parser.add_argument("fixture", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--port", type=int, default=8931)
    options = parser.parse_args()
    fixture = json.loads(options.fixture.read_text())
    fixture["world"].setdefault("lists", ["Inbox"])
    model = LocalModel(options.port, fixture["world"])
    if any("outcome" in turn["expect"] for case in fixture["cases"] for turn in case.get("turns", [])):
        pe.score_turn = lambda expect, observed: score_holdout(expect, observed)
        for case in fixture["cases"]:
            for turn in case["turns"]:
                turn["expect"]["action"] = turn["expect"]["outcome"]
    pe.run_swift_bridge = bridge
    pe.openai_post = model.respond
    pe.load_api_key = lambda: ""
    pe.calc_cost_usd = lambda *_, **__: 0.0
    options.output.unlink(missing_ok=True)
    with tempfile.TemporaryDirectory() as folder:
        source = Path(folder) / options.fixture.name
        source.write_text(json.dumps(fixture, ensure_ascii=False))
        summary = pe.run_benchmark(source, options.output, None, workers=4)
    print(options.fixture.name, f"{summary['passed']}/{summary['total']}", "unsafe", summary["unsafe"],
          "max prompt", max((t[0] for t in model.timings), default=0),
          {k: f"{v['pass']}/{v['total']}" for k, v in summary["by_category"].items()})
    for case in summary["details"]:
        if not case["pass"]:
            last = re.split(r" -> ", case["input"])[-1]
            print("-", case["id"], "UNSAFE" if case["unsafe"] else "", case["input"], "|",
                  model.trace.get(last), "|", str(case.get("reasons"))[:300])


if __name__ == "__main__":
    main()
