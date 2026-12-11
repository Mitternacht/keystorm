#!/usr/bin/env python3
"""Check durable lexical progress in a saved synthetic coordinator report."""

import argparse
from collections import Counter
import json
import math
from pathlib import Path
import re
import sys


FIXTURE_TEXT = (
    "Please keep the invoice local, not in the cloud. Send the short summary to Anna by Friday "
    "and keep forty two files in the project folder."
)
LONG_TEXT = (
    "The morning rain has stopped and the sun is coming through the kitchen window. "
    "I am going to walk down to the bakery and pick up some fresh bread. "
    "After lunch we can take the train to the coast and spend the afternoon by the water. "
    "Please bring a jacket because the air gets cool when the sun goes down."
)
# The recognized fixture formats "forty two" as digits. "to" is also acoustically ambiguous.
NUMBER_VARIANTS = {"forty", "two", "to"}
ANCHORS = (
    {"please", "invoice", "local"},
    {"send", "short", "summary", "anna"},
    {"files", "project", "folder"},
)
# Earliest durable anchor in each spoken phase, with broad feed-time bounds rather than word timestamps.
LONG_PHASES = (
    ({"morning", "rain", "stopped", "kitchen", "window"}, 0, 0.35),
    ({"walk", "bakery", "fresh", "bread"}, 0.12, 0.65),
    ({"lunch", "train", "coast", "afternoon", "water"}, 0.33, 0.88),
    ({"bring", "jacket", "air", "cool", "goes"}, 0.57, 1.0),
)
FIRST_WORD_MS = 1400
SHORT_GAP_MS = 2400
COLD_GAP_MS = 2750
LONG_GAP_MS = 2700


def require(condition, message):
    if not condition:
        raise ValueError(message)


def words(text):
    return re.findall(r"[a-z]+", text.casefold())


def timing(value):
    return type(value) in (int, float) and math.isfinite(value)


def reference_words(report, duration):
    script = words(FIXTURE_TEXT)
    script_counts = Counter(script)
    # Full-clip ASR timestamps are approximate. They rule out credit for a word before its estimated onset.
    reference = report["fixtureWordTimings"]
    estimates = [(words(entry["word"]), entry["startTime"], entry["endTime"]) for entry in reference]
    counts = Counter(token for tokens, _, _ in estimates for token in tokens)
    reference = {
        tokens[0]: start * 1000 for tokens, start, end in estimates
        if len(tokens) == 1 and script_counts[tokens[0]] == counts[tokens[0]] == 1
        and tokens[0] not in NUMBER_VARIANTS and timing(start) and timing(end) and 0 <= start <= end <= duration / 1000 + 0.1
    }
    require(len(reference) >= 12 and all(group & reference.keys() for group in ANCHORS),
            "Fixture ASR reference does not cover the expected word anchors")
    return [(word, reference[word]) for word in script if word in reference]


def aligned_words(reference, visible):
    """Align expected words in order, preferring earlier occurrences on ambiguous repeats."""
    previous = [()] * (len(visible) + 1)
    for index, word in reference:
        current = [()]
        for column, token in enumerate(visible, start=1):
            matches = (previous[column], current[-1])
            if word == token:
                matches += (previous[column - 1] + (index,),)
            current.append(min(matches, key=lambda match: (-len(match), match)))
        previous = current
    return set(previous[-1])


def inspect_take(take, fixture, reference, label, *, sustained=False):
    output = take.get("outputText")
    require(not take.get("failure") and take.get("insertedExactlyOnce") is True and isinstance(output, str) and output.strip(),
            f"{label}: Finish did not preserve the expected Clean/Verbatim and one-insertion outcome")
    require(take.get("savedFrames") == fixture["frames"],
            f"{label}: saved audio frame count is incomplete")
    metrics = [metric["kind"] for metric in take["runtimeMeasurements"]]
    require(sustained or metrics.count("speech.window") == 1,
            f"{label}: expected exactly one saved-audio decode at Finish")
    inspect_preview(take, reference, fixture["durationSeconds"] * 1000, label, sustained=sustained)


def inspect_preview(take, reference, duration, label, *, sustained=False):
    times, snapshots = take["liveTextUpdateMilliseconds"], take["visibleFixtureText"]
    feed = take["fixtureFeedMilliseconds"]
    require(timing(feed) and feed >= duration - 100 and len(times) == len(snapshots) and len(times) >= 2
            and all(timing(time) and 0 <= time <= feed for time in times)
            and all(a < b for a, b in zip(times, times[1:])), f"{label}: missing or invalid preview observations")

    expected = reference
    matched, old_tokens = [], None
    for time, text in zip(times, snapshots):
        tokens = words(text)
        if tokens != old_tokens:
            begun = [(index, word) for index, (word, onset) in enumerate(expected) if time >= onset]
            matched.append((time, aligned_words(begun, tokens)))
            old_tokens = tokens
    first_display = {}
    for index, (time, visible) in enumerate(matched):
        confirmed = visible if index + 1 == len(matched) else visible & matched[index + 1][1]
        for word_index in confirmed:
            first_display.setdefault(word_index, time)
    advances = sorted(set(first_display.values()))
    require(advances and advances[0] <= FIRST_WORD_MS, f"{label}: first fixture word did not appear by {FIRST_WORD_MS} ms")
    endpoints = [0, *advances, feed]
    gap = max(b - a for a, b in zip(endpoints, endpoints[1:]))
    limit = LONG_GAP_MS if sustained else COLD_GAP_MS if take["scenario"] == "cold" else SHORT_GAP_MS
    require(gap < limit, f"{label}: {gap:.0f} ms gap without a newly recognized fixture word (limit {limit} ms)")
    displayed = {expected[index][0]: time for index, time in first_display.items()}
    coverage = 70 if sustained else 80
    require(len(displayed) * 100 >= len(reference) * coverage,
            f"{label}: fewer than {coverage}% of tracked fixture words appeared")
    if sustained:
        previous_phase = -1
        for number, (anchors, lower, upper) in enumerate(LONG_PHASES, 1):
            hits = [displayed[word] for word in anchors & displayed.keys()
                    if lower * duration <= displayed[word] <= upper * feed and displayed[word] > previous_phase]
            require(hits, f"{label}: no ordered lexical progress in spoken phase {number}")
            previous_phase = min(hits)
    else:
        require(all(group & displayed.keys() for group in ANCHORS),
                f"{label}: expected an opening, middle, and closing word in the live transcript")
    print(f"{label}: {len(first_display)}/{len(expected)} fixture words, first {advances[0]:.0f} ms, longest lexical gap {gap:.0f} ms")


def verify(report):
    require(report.get("schemaVersion") == 1 and report.get("benchmarkKind") == "coordinator-synthetic-v1"
            and report.get("buildConfiguration") == "Release" and report.get("hostWorkspaceInitialized") is False,
            "Expected an isolated synthetic Release coordinator report")
    fixture, long_fixture = report["fixture"], report["longFixture"]
    for metadata, text in ((fixture, FIXTURE_TEXT), (long_fixture, LONG_TEXT)):
        require(metadata["text"] == text and type(metadata["frames"]) is int and metadata["frames"] > 0
                and timing(metadata["durationSeconds"]) and metadata["durationSeconds"] > 0,
                "Report does not describe the known synthetic speech fixtures")
    require(long_fixture["durationSeconds"] > 15 and long_fixture["frames"] > fixture["frames"],
            "Sustained fixture did not cross the short-dictation boundary")
    reference = reference_words(report, fixture["durationSeconds"] * 1000)
    long_script = words(LONG_TEXT)
    counts = Counter(long_script)
    # The long fixture is independent of the short acoustic reference. Repeated words cannot prove progress.
    long_reference = [(word, 0) for word in long_script if counts[word] == 1]
    passes = report["passes"]
    count = report.get("requestedWarmPassesPerMode")
    require(type(count) is int and 1 <= count <= 100, "Invalid requested warm pass count")
    expected_cases = Counter({("verbatim", "cold"): 1, ("verbatim", "warm"): count,
                              ("clean", "cold"): 1, ("clean", "prewarmedFirst"): 1, ("clean", "warm"): count})
    require(Counter((take["mode"], take["scenario"]) for take in passes) == expected_cases
            and len({(take["mode"], take["index"]) for take in passes}) == len(passes),
            "Missing or duplicate short coordinator cases")
    overlap, long = report.get("startDuringColdPrewarm"), report.get("longClean")
    require(overlap and long and (overlap["mode"], overlap["scenario"]) == ("clean", "cold") and
            (long["mode"], long["scenario"]) == ("clean", "warm"),
            "Expected the cold Clean overlap and sustained warm Clean cases")
    takes = [(take, f"{take['mode']} {take['scenario']} {take['index']}", False) for take in passes]
    takes.extend([(overlap, "clean start during cold prewarm", False), (long, "clean sustained", True)])
    errors = []
    for take, label, sustained in takes:
        try:
            if sustained:
                inspect_take(take, long_fixture, long_reference, label, sustained=True)
            else:
                inspect_take(take, fixture, reference, label)
        except (ValueError, KeyError, TypeError) as error:
            errors.append(str(error))
    require(not errors, "\n".join(errors))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    args = parser.parse_args()
    try:
        verify(json.loads(args.report.read_bytes()))
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"Live preview verification failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
