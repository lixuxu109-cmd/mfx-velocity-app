#!/usr/bin/env python3
"""Agreement statistics and a balanced Gauge R&R ANOVA (standard library only).

Two modes:

1. Default: paired agreement CSV (columns ``app,truth[,group]``)
   - bias = mean(app - truth)
   - MAE, RMSE
   - Bland-Altman: bias and 1.96 SD limits of agreement
   - Deming regression (errors-in-both-variables): slope = proportional error,
     intercept = constant offset; --lambda is the variance ratio
     Var(error in truth) / Var(error in app)
   - percentile bootstrap 95% CI for bias and MAE (--seed reproducible)
2. ``--gauge-rr``: balanced long table (e.g. ``unit,mount,day,rep,value``)
   with ANOVA variance components: repeatability (within cell),
   reproducibility (condition + part*condition interaction), %GRR and ndc.

The input values are in the unit named by ``--unit`` (default m/s).  ``--unit
mm`` or ``--unit mm/s`` multiplies every value and difference by 1000.  For
velocity pairs the unit label is then mm/s; for ROM pairs it is mm.

Examples
--------
    python3 Tools/metric_stats.py pairs.csv --out report.md --json-out report.json
    python3 Tools/metric_stats.py pairs.csv --lambda 1.5 --boot 2000 --seed 7
    python3 Tools/metric_stats.py study.csv --gauge-rr \
        --part-col unit --repro-cols mount,day,operator --value-col value

Exit code 0 = report written, 2 = unusable input/arguments.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import random
import sys
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple


class MetricStatsError(ValueError):
    """Input is too small or otherwise not analysable."""


# ---------------------------------------------------------------------------
# Small numeric helpers


def _mean(values: Sequence[float]) -> float:
    return sum(values) / len(values)


def _sample_variance(values: Sequence[float]) -> float:
    n = len(values)
    if n < 2:
        return 0.0
    m = _mean(values)
    return sum((value - m) ** 2 for value in values) / (n - 1)


def _percentile(sorted_values: Sequence[float], q: float) -> float:
    """Linear-interpolated percentile, q in [0, 1] (R type 7)."""
    n = len(sorted_values)
    if n == 0:
        raise MetricStatsError("cannot take a percentile of an empty sample")
    if n == 1:
        return sorted_values[0]
    position = (n - 1) * q
    lower = int(math.floor(position))
    upper = int(math.ceil(position))
    if lower == upper:
        return sorted_values[lower]
    fraction = position - lower
    return sorted_values[lower] * (1.0 - fraction) + sorted_values[upper] * fraction


def _finite(value: float, what: str) -> float:
    try:
        number = float(value)
    except (TypeError, ValueError):
        raise MetricStatsError(f"{what}: not a number ({value!r})")
    if not math.isfinite(number):
        raise MetricStatsError(f"{what}: non-finite value ({value!r})")
    return number


def _clean(values: Iterable[Any], what: str) -> List[float]:
    return [_finite(value, what) for value in values]


# ---------------------------------------------------------------------------
# Paired agreement mode


def deming_regression(
    app: Sequence[float], truth: Sequence[float], lam: float = 1.0
) -> Dict[str, Any]:
    """Deming (orthogonal least-squares) fit of app on truth.

    ``lam`` is the variance ratio of the truth error to the app error:
    lam = Var(error in truth) / Var(error in app).  lam=1 is orthogonal
    regression.  The reported slope is the proportional error (1 = no scale
    error) and intercept the constant offset.

    Degenerate inputs (zero variance, zero covariance with matched variances)
    return slope/intercept None with a ``degenerate`` reason instead of
    dividing by zero or reporting an infinite slope.
    """
    y = _clean(app, "app")
    x = _clean(truth, "truth")
    n = len(y)
    if n != len(x):
        raise MetricStatsError("app and truth must have the same length")
    if n < 3:
        raise MetricStatsError(
            f"need at least 3 paired observations for Deming regression (got {n})"
        )
    if not math.isfinite(lam) or lam <= 0:
        raise MetricStatsError("--lambda must be a positive finite variance ratio")

    mx, my = _mean(x), _mean(y)
    sxx = sum((v - mx) ** 2 for v in x) / (n - 1)
    syy = sum((v - my) ** 2 for v in y) / (n - 1)
    sxy = sum((v - mx) * (w - my) for v, w in zip(x, y)) / (n - 1)

    result: Dict[str, Any] = {
        "lambda": lam,
        "n": n,
        "sxx": sxx,
        "syy": syy,
        "sxy": sxy,
        "r": None,
        "slope": None,
        "intercept": None,
        "degenerate": None,
    }

    if sxx > 0 and syy > 0:
        result["r"] = sxy / math.sqrt(sxx * syy)

    if sxx == 0.0 and syy == 0.0:
        result["degenerate"] = "zero variance in both app and truth"
        return result
    if sxx == 0.0:
        result["degenerate"] = "truth has zero variance; slope is undefined (vertical)"
        return result
    if syy == 0.0:
        result["slope"] = 0.0
        result["intercept"] = my
        return result

    # Treat numerically zero covariance as exactly zero.  With no covariance
    # the Deming slope is 0, infinite, or indeterminate depending on whether
    # syy is below, above, or equal to lambda*sxx.
    covariance_tolerance = 1e-14 * math.sqrt(sxx * syy)
    if abs(sxy) <= covariance_tolerance:
        delta = syy - lam * sxx
        if delta < 0:
            result["slope"] = 0.0
            result["intercept"] = my
        else:
            result["degenerate"] = (
                "zero covariance: slope is vertical (infinite) or indeterminate"
            )
        return result

    delta = syy - lam * sxx
    discriminant = delta * delta + 4.0 * lam * sxy * sxy
    slope = (delta + math.sqrt(discriminant)) / (2.0 * sxy)
    if not math.isfinite(slope):
        result["degenerate"] = "slope is not finite"
        return result
    result["slope"] = slope
    result["intercept"] = my - slope * mx
    return result


def bland_altman(app: Sequence[float], truth: Sequence[float]) -> Dict[str, Any]:
    """Bias and 1.96-SD limits of agreement (app - truth)."""
    y = _clean(app, "app")
    x = _clean(truth, "truth")
    if len(y) != len(x):
        raise MetricStatsError("app and truth must have the same length")
    n = len(y)
    if n < 3:
        raise MetricStatsError(
            f"need at least 3 paired observations for Bland-Altman (got {n})"
        )
    diffs = [a - t for a, t in zip(y, x)]
    bias = _mean(diffs)
    sd = math.sqrt(_sample_variance(diffs))
    return {
        "bias": bias,
        "sd": sd,
        "lower": bias - 1.96 * sd,
        "upper": bias + 1.96 * sd,
    }


def bootstrap_ci(
    app: Sequence[float],
    truth: Sequence[float],
    *,
    reps: int = 2000,
    seed: int = 0,
    alpha: float = 0.05,
) -> Dict[str, Any]:
    """Percentile bootstrap CI for bias and MAE (resample paired rows)."""
    y = _clean(app, "app")
    x = _clean(truth, "truth")
    if len(y) != len(x):
        raise MetricStatsError("app and truth must have the same length")
    n = len(y)
    if n < 3:
        raise MetricStatsError(f"need at least 3 paired observations to bootstrap (got {n})")
    if reps < 1:
        raise MetricStatsError("--boot must be at least 1")
    if not (0.0 < alpha < 1.0):
        raise MetricStatsError("alpha must be in (0, 1)")

    rng = random.Random(seed)
    biases: List[float] = []
    maes: List[float] = []
    for _ in range(reps):
        indices = [rng.randrange(n) for _ in range(n)]
        diffs = [y[i] - x[i] for i in indices]
        biases.append(sum(diffs) / n)
        maes.append(sum(abs(d) for d in diffs) / n)
    biases.sort()
    maes.sort()
    low = alpha / 2.0
    high = 1.0 - alpha / 2.0
    return {
        "reps": reps,
        "seed": seed,
        "level": 1.0 - alpha,
        "bias_ci": [_percentile(biases, low), _percentile(biases, high)],
        "mae_ci": [_percentile(maes, low), _percentile(maes, high)],
    }


def _pair_stats_core(
    app: Sequence[float],
    truth: Sequence[float],
    *,
    lam: float,
    reps: int,
    seed: int,
    alpha: float,
) -> Dict[str, Any]:
    y = _clean(app, "app")
    x = _clean(truth, "truth")
    if len(y) != len(x):
        raise MetricStatsError("app and truth must have the same length")
    n = len(y)
    if n < 3:
        raise MetricStatsError(
            f"need at least 3 paired observations (got {n}); "
            "bias/MAE are still defined but the CI and regression are not"
        )
    diffs = [a - t for a, t in zip(y, x)]
    bias = sum(diffs) / n
    mae = sum(abs(d) for d in diffs) / n
    rmse = math.sqrt(sum(d * d for d in diffs) / n)
    deming = deming_regression(y, x, lam=lam)
    bl = bland_altman(y, x)
    boot = bootstrap_ci(y, x, reps=reps, seed=seed, alpha=alpha)

    warnings: List[str] = []
    if n < 10:
        warnings.append(
            f"small sample (n={n}): the bootstrap CI can be wide; "
            "do not treat a threshold decision as precise"
        )
    if deming["r"] is not None and deming["r"] * deming["r"] < 0.25:
        warnings.append(
            "low correlation (|r| < 0.5): the Deming slope may be unstable; "
            "check the scatter before interpreting it"
        )
    return {
        "n": n,
        "mean_app": _mean(y),
        "mean_truth": _mean(x),
        "bias": bias,
        "mae": mae,
        "rmse": rmse,
        "sd_difference": bl["sd"],
        "bland_altman": bl,
        "deming": deming,
        "bootstrap": boot,
        "warnings": warnings,
    }


def pair_stats(
    app: Sequence[float],
    truth: Sequence[float],
    *,
    lam: float = 1.0,
    reps: int = 2000,
    seed: int = 0,
    alpha: float = 0.05,
    scale: float = 1.0,
    unit: str = "m/s",
    groups: Optional[Sequence[str]] = None,
) -> Dict[str, Any]:
    """Full agreement report; optional per-group breakdown."""
    if not math.isfinite(scale) or scale <= 0:
        raise MetricStatsError("unit scale must be positive and finite")
    y = [v * scale for v in _clean(app, "app")]
    x = [v * scale for v in _clean(truth, "truth")]
    if len(y) != len(x):
        raise MetricStatsError("app and truth must have the same length")
    if groups is not None and len(groups) != len(y):
        raise MetricStatsError("group column length does not match the pairs")
    if len(y) < 3:
        raise MetricStatsError(
            f"need at least 3 paired observations (got {len(y)}); "
            "bias/MAE are still defined but the CI and regression are not"
        )
    result = _pair_stats_core(
        y, x, lam=lam, reps=reps, seed=seed, alpha=alpha
    )
    result["mode"] = "agreement"
    result["unit"] = unit
    if groups is not None:
        labels: List[str] = []
        by_label: Dict[str, List[int]] = {}
        for index, group in enumerate(groups):
            label = str(group)
            if label not in by_label:
                labels.append(label)
                by_label[label] = []
            by_label[label].append(index)
        entries = []
        for label in labels:
            indices = by_label[label]
            if len(indices) < 3:
                raise MetricStatsError(
                    f"group {label!r} has {len(indices)} pairs; need at least 3"
                )
            entry = _pair_stats_core(
                [y[i] for i in indices],
                [x[i] for i in indices],
                lam=lam,
                reps=reps,
                seed=seed,
                alpha=alpha,
            )
            entry["group"] = label
            entries.append(entry)
        result["groups"] = entries
    return result


# ---------------------------------------------------------------------------
# Gauge R&R mode (balanced crossed random-effects ANOVA)


def gauge_rr(
    rows: Sequence[Dict[str, Any]],
    *,
    part_col: str = "unit",
    repro_cols: Sequence[str] = ("operator",),
    value_col: str = "value",
) -> Dict[str, Any]:
    """Balanced two-factor Gauge R&R ANOVA.

    The part/unit factor is ``part_col``.  ``repro_cols`` are combined into one
    "measurement condition" factor (e.g. mount x day x operator); the
    condition's variance component plus the part*condition interaction is the
    reproducibility term.  Repetitions inside a part*condition cell give
    repeatability.

    Requires a fully balanced design: at least 2 parts, at least 2 repeats in
    every part*condition cell.  With one condition level the design reduces to
    one-way repeatability (reproducibility is reported as 0).
    """
    if not rows:
        raise MetricStatsError("no gauge measurements")
    columns = set(rows[0].keys())
    for column in [part_col, value_col, *repro_cols]:
        if column not in columns:
            raise MetricStatsError(f"CSV has no column {column!r}")

    cells: Dict[Tuple[str, Tuple[str, ...]], List[float]] = {}
    for line_number, row in enumerate(rows, start=2):
        part = str(row[part_col])
        condition = tuple(str(row[c]) for c in repro_cols)
        value = _finite(row[value_col], f"value at row {line_number}")
        cells.setdefault((part, condition), []).append(value)

    parts = sorted({key[0] for key in cells})
    conditions = sorted({key[1] for key in cells})
    if len(parts) < 2:
        raise MetricStatsError("Gauge R&R needs at least 2 parts (units)")
    repeats = {len(values) for values in cells.values()}
    if len(repeats) != 1:
        raise MetricStatsError(
            "unbalanced design: every part x condition cell must have the same "
            f"number of repeats (got {sorted(repeats)})"
        )
    r = next(iter(repeats))
    if r < 2:
        raise MetricStatsError(
            "Gauge R&R needs at least 2 repeats per part x condition cell; "
            "with one repeat there is no repeatability estimate"
        )
    for part in parts:
        for condition in conditions:
            if (part, condition) not in cells:
                raise MetricStatsError(
                    "unbalanced design: missing cell "
                    f"part={part!r}, condition={condition!r}"
                )

    p = len(parts)
    c = len(conditions)
    all_values = [value for values in cells.values() for value in values]
    grand = _mean(all_values)

    part_means = {
        part: _mean([v for key, values in cells.items() if key[0] == part for v in values])
        for part in parts
    }
    condition_means = {
        condition: _mean(
            [v for key, values in cells.items() if key[1] == condition for v in values]
        )
        for condition in conditions
    }
    cell_means = {key: _mean(values) for key, values in cells.items()}

    ss_part = c * r * sum((part_means[p_] - grand) ** 2 for p_ in parts)
    ss_condition = p * r * sum((condition_means[c_] - grand) ** 2 for c_ in conditions)
    ss_cells = r * sum((cell_means[key] - grand) ** 2 for key in cells)
    ss_interaction = max(0.0, ss_cells - ss_part - ss_condition)
    ss_repeat = sum(
        (value - cell_means[key]) ** 2
        for key, values in cells.items()
        for value in values
    )

    df_part = p - 1
    df_condition = c - 1
    df_interaction = df_part * df_condition
    df_repeat = p * c * (r - 1)

    ms_part = ss_part / df_part
    ms_condition = ss_condition / df_condition if df_condition > 0 else 0.0
    ms_interaction = ss_interaction / df_interaction if df_interaction > 0 else 0.0
    ms_repeat = ss_repeat / df_repeat

    var_repeat = ms_repeat
    if c >= 2:
        var_interaction = max(0.0, (ms_interaction - ms_repeat) / r)
        var_condition = max(0.0, (ms_condition - ms_interaction) / (p * r))
        var_part = max(0.0, (ms_part - ms_interaction) / (c * r))
    else:
        # One condition level: no condition main effect or interaction.
        var_interaction = 0.0
        var_condition = 0.0
        var_part = max(0.0, (ms_part - ms_repeat) / r)

    var_repro = var_condition + var_interaction
    var_grr = var_repeat + var_repro
    var_total = var_part + var_grr

    sigma_part = math.sqrt(var_part)
    sigma_repro = math.sqrt(var_repro)
    sigma_repeat = math.sqrt(var_repeat)
    sigma_grr = math.sqrt(var_grr)
    sigma_total = math.sqrt(var_total)

    percent_grr = 100.0 * sigma_grr / sigma_total if sigma_total > 0 else 0.0
    percent_contribution = 100.0 * var_grr / var_total if var_total > 0 else 0.0
    percent_repeat = 100.0 * sigma_repeat / sigma_total if sigma_total > 0 else 0.0
    percent_repro = 100.0 * sigma_repro / sigma_total if sigma_total > 0 else 0.0
    if var_grr > 0:
        ndc: Optional[int] = int(math.floor(1.41 * sigma_part / sigma_grr))
    else:
        ndc = None

    condition_entries = [
        {
            "condition": {
                column: value for column, value in zip(repro_cols, condition)
            }
            if repro_cols
            else {},
            "mean": condition_means[condition],
        }
        for condition in conditions
    ]
    condition_values = list(condition_means.values())
    max_condition_difference = (
        max(condition_values) - min(condition_values)
        if len(condition_values) > 1
        else 0.0
    )

    return {
        "mode": "gauge_rr",
        "n": len(all_values),
        "parts": p,
        "conditions": c,
        "repeats_per_cell": r,
        "part_column": part_col,
        "condition_columns": list(repro_cols),
        "value_column": value_col,
        "grand_mean": grand,
        "part_means": {str(part): part_means[part] for part in parts},
        "condition_means": condition_entries,
        "max_condition_mean_difference": max_condition_difference,
        "sum_of_squares": {
            "part": ss_part,
            "condition": ss_condition,
            "interaction": ss_interaction,
            "repeat": ss_repeat,
        },
        "mean_squares": {
            "part": ms_part,
            "condition": ms_condition,
            "interaction": ms_interaction,
            "repeat": ms_repeat,
        },
        "variance_components": {
            "part": var_part,
            "condition": var_condition,
            "interaction": var_interaction,
            "reproducibility": var_repro,
            "repeatability": var_repeat,
            "grr": var_grr,
            "total": var_total,
        },
        "standard_deviations": {
            "part": sigma_part,
            "reproducibility": sigma_repro,
            "repeatability": sigma_repeat,
            "grr": sigma_grr,
            "total": sigma_total,
        },
        "percent_grr": percent_grr,
        "percent_contribution": percent_contribution,
        "percent_repeatability": percent_repeat,
        "percent_reproducibility": percent_repro,
        "ndc": ndc,
    }


# ---------------------------------------------------------------------------
# CSV input


def _read_csv(path: Path) -> Tuple[List[str], List[Dict[str, str]]]:
    try:
        with path.open("r", encoding="utf-8-sig", newline="") as handle:
            reader = csv.DictReader(handle)
            fieldnames = reader.fieldnames or []
            rows = list(reader)
    except FileNotFoundError:
        raise MetricStatsError(f"file not found: {path}")
    except OSError as error:
        raise MetricStatsError(f"cannot read {path}: {error}")
    if not fieldnames:
        raise MetricStatsError(f"{path}: empty CSV (no header)")
    return fieldnames, rows


def _numeric_column(
    rows: Sequence[Dict[str, str]], column: str, what: str, path: Path
) -> List[float]:
    values: List[float] = []
    for line_number, row in enumerate(rows, start=2):
        raw = row.get(column)
        if raw is None or str(raw).strip() == "":
            raise MetricStatsError(f"{path}:{line_number}: empty {what} ({column})")
        values.append(_finite(str(raw).strip(), f"{path}:{line_number} {what}"))
    return values


def load_pairs(
    path: Path, *, app_col: str = "app", truth_col: str = "truth", group_col: str = "group"
) -> Tuple[List[float], List[float], Optional[List[str]]]:
    fields, rows = _read_csv(path)
    if not rows:
        raise MetricStatsError(f"{path}: no data rows")
    for column in (app_col, truth_col):
        if column not in fields:
            raise MetricStatsError(
                f"{path}: missing column {column!r} (columns: {', '.join(fields)})"
            )
    app = _numeric_column(rows, app_col, "app value", path)
    truth = _numeric_column(rows, truth_col, "truth value", path)
    groups: Optional[List[str]] = None
    if group_col and group_col in fields:
        groups = [
            str(row.get(group_col, "")).strip() or "(unlabeled)" for row in rows
        ]
    return app, truth, groups


def load_gauge_rows(
    path: Path,
    *,
    part_col: str,
    repro_cols: Sequence[str],
    value_col: str,
    rep_col: Optional[str] = None,
) -> List[Dict[str, str]]:
    fields, rows = _read_csv(path)
    if not rows:
        raise MetricStatsError(f"{path}: no data rows")
    wanted = [part_col, value_col, *repro_cols]
    if rep_col:
        wanted.append(rep_col)
    for column in wanted:
        if column not in fields:
            raise MetricStatsError(
                f"{path}: missing column {column!r} (columns: {', '.join(fields)})"
            )
    if rep_col:
        seen = set()
        for line_number, row in enumerate(rows, start=2):
            key = (row.get(part_col), tuple(row.get(c) for c in repro_cols), row.get(rep_col))
            if key in seen:
                raise MetricStatsError(
                    f"{path}:{line_number}: duplicate rep label {row.get(rep_col)!r} "
                    "inside the same part x condition cell"
                )
            seen.add(key)
    return rows


# ---------------------------------------------------------------------------
# Markdown output


def _fmt(value: Any, digits: int = 6) -> str:
    if value is None:
        return "n/a"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if not math.isfinite(value):
            return "n/a"
        return f"{value:.{digits}g}"
    return str(value)


def _ci_text(interval: Sequence[float], digits: int = 6) -> str:
    return f"[{_fmt(interval[0], digits)}, {_fmt(interval[1], digits)}]"


def pair_markdown(stats: Dict[str, Any]) -> str:
    unit = stats["unit"]
    deming = stats["deming"]
    boot = stats["bootstrap"]
    ba = stats["bland_altman"]
    lines: List[str] = []
    lines.append("# Metric agreement report")
    lines.append("")
    lines.append(f"- paired observations: **n = {stats['n']}**")
    lines.append(f"- unit: {unit} (values and all differences are in this unit)")
    lines.append(
        f"- Deming variance ratio lambda = {_fmt(deming['lambda'])} "
        "(Var(error in truth) / Var(error in app))"
    )
    lines.append(
        f"- bootstrap: {boot['reps']} resamples, seed {boot['seed']}, "
        f"{_fmt(100 * boot['level'], 4)}% percentile CI"
    )
    lines.append("")
    lines.append("## Overall")
    lines.append("")
    lines.append("| statistic | value |")
    lines.append("| --- | ---: |")
    lines.append(f"| mean(app) | {_fmt(stats['mean_app'])} {unit} |")
    lines.append(f"| mean(truth) | {_fmt(stats['mean_truth'])} {unit} |")
    lines.append(f"| bias = mean(app − truth) | {_fmt(stats['bias'])} {unit} |")
    lines.append(f"| MAE | {_fmt(stats['mae'])} {unit} |")
    lines.append(f"| RMSE | {_fmt(stats['rmse'])} {unit} |")
    lines.append(f"| SD of differences | {_fmt(stats['sd_difference'])} {unit} |")
    lines.append(f"| Bland–Altman bias | {_fmt(ba['bias'])} {unit} |")
    lines.append(f"| Bland–Altman lower LoA (bias − 1.96 SD) | {_fmt(ba['lower'])} {unit} |")
    lines.append(f"| Bland–Altman upper LoA (bias + 1.96 SD) | {_fmt(ba['upper'])} {unit} |")
    lines.append(f"| Deming slope (proportional error) | {_fmt(deming['slope'])} |")
    lines.append(f"| Deming intercept (constant offset) | {_fmt(deming['intercept'])} {unit} |")
    lines.append(f"| correlation r | {_fmt(deming['r'])} |")
    lines.append("")
    lines.append(f"Fitted relation: app ≈ intercept + slope × truth = "
                 f"{_fmt(deming['intercept'])} + {_fmt(deming['slope'])} × truth "
                 f"({unit}).")
    if deming.get("degenerate"):
        lines.append(f"Deming fit is degenerate: {deming['degenerate']}.")
    lines.append("")
    lines.append("Bootstrap 95% CIs (percentile):")
    lines.append("")
    lines.append(f"- bias: {_ci_text(boot['bias_ci'])} {unit}")
    lines.append(f"- MAE: {_ci_text(boot['mae_ci'])} {unit}")
    lines.append("")
    for warning in stats.get("warnings", []):
        lines.append(f"> Warning: {warning}")
    if stats.get("warnings"):
        lines.append("")

    groups = stats.get("groups")
    if groups:
        lines.append("## Per group")
        lines.append("")
        lines.append(
            "| group | n | bias | MAE | RMSE | BA lower LoA | BA upper LoA | "
            "Deming slope | Deming intercept |"
        )
        lines.append("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for group in groups:
            lines.append(
                "| {g} | {n} | {bias} | {mae} | {rmse} | {lo} | {hi} | {slope} | {int} |".format(
                    g=group.get("group", ""),
                    n=group["n"],
                    bias=_fmt(group["bias"]),
                    mae=_fmt(group["mae"]),
                    rmse=_fmt(group["rmse"]),
                    lo=_fmt(group["bland_altman"]["lower"]),
                    hi=_fmt(group["bland_altman"]["upper"]),
                    slope=_fmt(group["deming"]["slope"]),
                    int=_fmt(group["deming"]["intercept"]),
                )
            )
        lines.append("")
        lines.append(
            "Values in the table use the same unit as the overall report: "
            f"{unit}."
        )
        lines.append("")
    return "\n".join(lines)


def gauge_markdown(stats: Dict[str, Any], unit: str) -> str:
    vc = stats["variance_components"]
    sd = stats["standard_deviations"]
    lines: List[str] = []
    lines.append("# Gauge R&R — balanced ANOVA")
    lines.append("")
    lines.append(
        f"- measurements: n = {stats['n']} · parts {stats['parts']} × "
        f"conditions {stats['conditions']} × repeats {stats['repeats_per_cell']}"
    )
    if stats["condition_columns"]:
        lines.append(
            "- condition factor: "
            + " × ".join(stats["condition_columns"])
            + " (combined as one reproducibility condition)"
        )
    else:
        lines.append("- condition factor: none (one condition level)")
    lines.append(f"- unit: {unit}; part column: {stats['part_column']}")
    lines.append("")
    lines.append("| component | variance | SD | % study variation |")
    lines.append("| --- | ---: | ---: | ---: |")
    lines.append(
        f"| Repeatability (within cell) | {_fmt(vc['repeatability'])} | "
        f"{_fmt(sd['repeatability'])} | {_fmt(stats['percent_repeatability'])}% |"
    )
    lines.append(
        f"| Reproducibility (condition + interaction) | {_fmt(vc['reproducibility'])} | "
        f"{_fmt(sd['reproducibility'])} | {_fmt(stats['percent_reproducibility'])}% |"
    )
    lines.append(
        f"| GRR (repeatability + reproducibility) | {_fmt(vc['grr'])} | "
        f"{_fmt(sd['grr'])} | **{_fmt(stats['percent_grr'])}%** |"
    )
    lines.append(
        f"| Part-to-part | {_fmt(vc['part'])} | {_fmt(sd['part'])} | — |"
    )
    lines.append(
        f"| Total | {_fmt(vc['total'])} | {_fmt(sd['total'])} | 100% |"
    )
    lines.append("")
    lines.append(f"- **%GRR (study variation) = {_fmt(stats['percent_grr'])}%**")
    lines.append(
        f"- % contribution (GRR variance / total variance) = "
        f"{_fmt(stats['percent_contribution'])}%"
    )
    lines.append(f"- ndc = {_fmt(stats['ndc'])}")
    lines.append(
        f"- max difference between condition means = "
        f"{_fmt(stats['max_condition_mean_difference'])} {unit}"
    )
    lines.append("")
    lines.append(
        "Decision guide (proposed, pending lead/user confirmation): <10% "
        "acceptable; 10–30% conditional on the use; >30% unacceptable. "
        "ndc ≥ 5 is desirable. A mean difference > 0.02 m/s between mounts/days "
        "means fix the fixture before collecting more repeats."
    )
    lines.append("")
    lines.append("## Condition means")
    lines.append("")
    if stats["condition_means"]:
        for entry in stats["condition_means"]:
            label = ", ".join(
                f"{key}={value}" for key, value in entry["condition"].items()
            ) or "(single condition)"
            lines.append(f"- {label}: {_fmt(entry['mean'])} {unit}")
    else:
        lines.append("- (single condition)")
    lines.append("")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# CLI


UNIT_SCALE = {
    "m": 1.0,
    "m/s": 1.0,
    "mm": 1000.0,
    "mm/s": 1000.0,
}


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Paired agreement statistics (Deming, Bland-Altman, bootstrap CI) "
            "or balanced Gauge R&R ANOVA. Standard library only."
        )
    )
    parser.add_argument("csv_path", nargs="?", help="input CSV")
    parser.add_argument(
        "--unit",
        default="m/s",
        help="value unit: m, m/s (default), mm or mm/s (x1000 conversion)",
    )
    parser.add_argument("--app-col", default="app")
    parser.add_argument("--truth-col", default="truth")
    parser.add_argument("--group-col", default="group")
    parser.add_argument(
        "--lambda",
        dest="lam",
        type=float,
        default=1.0,
        help="Deming variance ratio Var(error in truth)/Var(error in app)",
    )
    parser.add_argument("--boot", type=int, default=2000, help="bootstrap resamples")
    parser.add_argument("--seed", type=int, default=0, help="bootstrap RNG seed")
    parser.add_argument("--out", help="Markdown report output path")
    parser.add_argument("--json-out", help="JSON result output path")
    parser.add_argument(
        "--gauge-rr",
        action="store_true",
        help="Gauge R&R mode: read a balanced long table and run ANOVA",
    )
    parser.add_argument("--part-col", default="unit")
    parser.add_argument(
        "--repro-cols",
        default=None,
        help=(
            "comma-separated condition columns for Gauge R&R; default: any of "
            "operator,person,appraiser,mount,day present in the CSV"
        ),
    )
    parser.add_argument("--value-col", default="value")
    parser.add_argument("--rep-col", default="rep")
    return parser


def _write_text(path_text: str, text: str) -> Path:
    path = Path(path_text)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text.rstrip() + "\n", encoding="utf-8")
    return path


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = _build_parser().parse_args(argv)
    if not args.csv_path:
        print("error: an input CSV path is required", file=sys.stderr)
        return 2
    path = Path(args.csv_path)
    unit_key = args.unit.strip().lower()
    if unit_key not in UNIT_SCALE:
        print(
            f"error: unknown --unit {args.unit!r}; use one of "
            + ", ".join(sorted(UNIT_SCALE)),
            file=sys.stderr,
        )
        return 2
    scale = UNIT_SCALE[unit_key]
    unit_label = args.unit.strip()

    try:
        if args.gauge_rr:
            fields, _ = _read_csv(path)
            if args.repro_cols is None:
                repro_cols = [
                    c
                    for c in ("operator", "person", "appraiser", "mount", "day")
                    if c in fields
                ]
            else:
                repro_cols = [c.strip() for c in args.repro_cols.split(",") if c.strip()]
            rep_col = args.rep_col if args.rep_col and args.rep_col in fields else None
            rows = load_gauge_rows(
                path,
                part_col=args.part_col,
                repro_cols=repro_cols,
                value_col=args.value_col,
                rep_col=rep_col,
            )
            if scale != 1.0:
                rows = [
                    {**row, args.value_col: str(_finite(row[args.value_col], "value") * scale)}
                    for row in rows
                ]
            stats = gauge_rr(
                rows,
                part_col=args.part_col,
                repro_cols=repro_cols,
                value_col=args.value_col,
            )
            stats["unit"] = unit_label
            markdown = gauge_markdown(stats, unit_label)
        else:
            app, truth, groups = load_pairs(
                path,
                app_col=args.app_col,
                truth_col=args.truth_col,
                group_col=args.group_col,
            )
            stats = pair_stats(
                app,
                truth,
                lam=args.lam,
                reps=args.boot,
                seed=args.seed,
                scale=scale,
                unit=unit_label,
                groups=groups,
            )
            stats["mode"] = "agreement"
            markdown = pair_markdown(stats)
    except MetricStatsError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2

    if args.out:
        _write_text(args.out, markdown)
    else:
        sys.stdout.write(markdown.rstrip() + "\n")
    if args.json_out:
        _write_text(
            args.json_out,
            json.dumps(stats, ensure_ascii=False, indent=2, sort_keys=True),
        )
    if args.out and not args.json_out:
        print(args.out)
    elif args.out:
        print(f"{args.out} (Markdown), {args.json_out} (JSON)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
