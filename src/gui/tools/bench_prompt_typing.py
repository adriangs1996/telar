#!/usr/bin/env python3
"""Measure a real Zsh loop typed into the Telar prompt at 100 and 120 WPM."""
import argparse
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from benchmark_host import HostLoadGate, HostLoadRejected
from bench_stack import executable_identity, percentile


def measure(probe, runtime, wpm, log):
    env = dict(os.environ, TELAR_GUI_TEST_RUNTIME=str(runtime),
               TELAR_GUI_TEST_PROMPT_TYPING_WPM=str(wpm),
               PATH=str(runtime.parent) + os.pathsep + os.environ.get('PATH', ''))
    if sys.platform == 'darwin':
        env.setdefault('QT_MAC_DISABLE_FOREGROUND_APPLICATION_TRANSFORM', '1')
    with log.open('w') as stream:
        completed = subprocess.run([probe, 'typesMultilineLoop'], env=env, stdout=stream,
                                   stderr=subprocess.STDOUT, timeout=90)
    prefix = 'prompt-typing {'
    reports = [json.loads(line[line.index(prefix) + len('prompt-typing '):])
               for line in log.read_text().splitlines() if prefix in line]
    if completed.returncode != 0 or len(reports) != 1:
        raise RuntimeError(f'Typing test failed or skipped. See {log}')
    report = reports[0]
    dispatch = report['dispatch_ms']
    swaps = report['swap_ms']
    latencies = [sample for sample in swaps if sample is not None]
    if (len(dispatch) < 2 or len(dispatch) != len(swaps) or not latencies
            or any(not math.isfinite(value) or value < 0 for value in dispatch + latencies)
            or any(right <= left for left, right in zip(dispatch, dispatch[1:]))):
        raise ValueError(f'Invalid key samples in {log}')

    interval = 60_000 / (5 * wpm)
    report.update(wpm=wpm, p50_ms=statistics.median(latencies), p95_ms=percentile(latencies, .95),
                  missing_swaps=len(swaps) - len(latencies),
                  swaps_over_interval=sum(sample >= interval for sample in latencies),
                  max_dispatch_late_ms=max(actual - index * interval
                                           for index, actual in enumerate(dispatch)),
                  actual_wpm=(len(dispatch) - 1) * 12_000 / (dispatch[-1] - dispatch[0]))
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('probe', type=Path, help='Release gui-prompt-window-test')
    parser.add_argument('runtime', type=Path, help='Release telar CLI next to telar-runtime')
    parser.add_argument('output', type=Path, help='new directory for samples and host observations')
    parser.add_argument('--baseline', type=Path, help='baseline Release test with the same typing case')
    parser.add_argument('--rounds', type=int, default=3)
    parser.add_argument('--max-load', type=float, nargs=2, metavar=('ONE_MINUTE', 'FIVE_MINUTES'))
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error('--rounds must be positive')
    variants = {'telar': args.probe.resolve(strict=True)}
    if args.baseline is not None:
        variants = {'baseline': args.baseline.resolve(strict=True), **variants}
    runtime = args.runtime.resolve(strict=True)
    args.output.mkdir()
    host = HostLoadGate(args.output / 'host-load.json', args.max_load)
    runs = []
    sizes = set()
    for round_index in range(args.rounds):
        speeds = (100, 120) if round_index % 2 == 0 else (120, 100)
        order = list(variants) if round_index % 2 == 0 else list(reversed(variants))
        for wpm in speeds:
            for label in order:
                name = f'{round_index + 1}-{wpm}-{label}'
                with host.run(name):
                    run = measure(variants[label], runtime, wpm, args.output / f'{name}.log')
                runs.append(dict(run, variant=label, round=round_index + 1))
                (args.output / 'runs.json').write_text(json.dumps(runs, indent=2) + '\n')
                sizes.add((run['width_px'], run['height_px']))

    host.finish()
    if len(sizes) != 1:
        raise ValueError(f'Window pixel dimensions varied across runs: {sorted(sizes)}')
    summary = {}
    for label in variants:
        for wpm in (100, 120):
            samples = [run for run in runs if run['variant'] == label and run['wpm'] == wpm]
            summary[f'{label}/{wpm}'] = {
                **{name: statistics.median(run[name] for run in samples)
                   for name in ('p50_ms', 'p95_ms', 'actual_wpm')},
                **{name: sum(run[name] for run in samples)
                   for name in ('missing_swaps', 'swaps_over_interval')},
                'max_dispatch_late_ms': max(run['max_dispatch_late_ms'] for run in samples),
                'keys': sum(len(run['swap_ms']) for run in samples),
            }
    report = dict(probes={label: executable_identity(path) for label, path in variants.items()},
                  cli=executable_identity(runtime),
                  runtime=executable_identity(runtime.with_name('telar-runtime')),
                  viewport=next(iter(sizes)), summary=summary)
    (args.output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    try:
        main()
    except HostLoadRejected as error:
        sys.exit(str(error))
