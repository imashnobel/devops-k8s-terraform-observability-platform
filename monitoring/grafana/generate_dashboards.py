#!/usr/bin/env python3
"""Generates the three dashboard JSON files. Re-run after editing: python3 monitoring/grafana/generate_dashboards.py
The JSON files are committed; Grafana loads them via file provisioning (no UI configuration)."""

import json
import pathlib

OUT = pathlib.Path(__file__).parent / "dashboards"
PROM = {"type": "prometheus", "uid": "prometheus"}
LOKI = {"type": "loki", "uid": "loki"}


def ts(pid, title, x, y, w, h, targets, unit="short", extra=None):
    p = {
        "id": pid,
        "type": "timeseries",
        "title": title,
        "datasource": PROM,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "fieldConfig": {"defaults": {"unit": unit, "custom": {"fillOpacity": 10}}, "overrides": []},
        "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}},
        "targets": [
            {"refId": chr(65 + i), "expr": e, "legendFormat": lg, "datasource": PROM}
            for i, (e, lg) in enumerate(targets)
        ],
    }
    if extra:
        p["fieldConfig"]["defaults"].update(extra)
    return p


def logs(pid, title, x, y, w, h, expr):
    return {
        "id": pid,
        "type": "logs",
        "title": title,
        "datasource": LOKI,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "options": {
            "showTime": True,
            "wrapLogMessage": True,
            "sortOrder": "Descending",
            "enableLogDetails": True,
            "prettifyLogMessage": True,
        },
        "targets": [{"refId": "A", "expr": expr, "datasource": LOKI}],
    }


def dash(uid, title, panels, tags):
    return {
        "uid": uid,
        "title": title,
        "tags": tags,
        "schemaVersion": 39,
        "version": 1,
        "editable": False,
        "refresh": "10s",
        "time": {"from": "now-30m", "to": "now"},
        "timezone": "browser",
        "panels": panels,
        "templating": {"list": []},
        "annotations": {"list": []},
    }


app = dash(
    "app-overview",
    "Application",
    [
        ts(
            1,
            "Request rate (req/s) by status",
            0,
            0,
            8,
            8,
            [('sum by (status) (rate(http_requests_total{path!="/metrics"}[1m]))', "{{status}}")],
            "reqps",
        ),
        ts(
            2,
            "Error rate (5xx ratio)",
            8,
            0,
            8,
            8,
            [
                (
                    "sum(rate(http_errors_total[1m])) / clamp_min(sum(rate(http_requests_total[1m])), 1e-9)",
                    "5xx ratio",
                )
            ],
            "percentunit",
            {"min": 0},
        ),
        ts(
            3,
            "Latency p50 / p95 / p99",
            16,
            0,
            8,
            8,
            [
                (
                    f"histogram_quantile({q}, sum by (le) (rate(http_request_duration_seconds_bucket[5m])))",
                    f"p{int(q*100)}",
                )
                for q in (0.5, 0.95, 0.99)
            ],
            "s",
        ),
        ts(
            4,
            "Errors per second by path",
            0,
            8,
            12,
            7,
            [("sum by (path) (rate(http_errors_total[1m]))", "{{path}}")],
            "reqps",
        ),
        ts(5, "Instance up", 12, 8, 12, 7, [('up{job="app"}', "{{instance}}")]),
        # Loki panels next to the metrics: investigate a spike in the same view.
        logs(6, "App error logs (Loki, level=error)", 0, 15, 12, 10, '{service="app", level="error"}'),
        logs(7, "All app logs (Loki)", 12, 15, 12, 10, '{service="app"}'),
    ],
    ["app", "devops-task"],
)

host = dash(
    "host-overview",
    "Host (Node Exporter)",
    [
        ts(
            1,
            "CPU usage %",
            0,
            0,
            12,
            8,
            [
                ('100 - (avg(rate(node_cpu_seconds_total{mode="idle"}[2m])) * 100)', "total"),
                (
                    'sum by (mode) (rate(node_cpu_seconds_total{mode=~"user|system|iowait"}[2m])) * 100 / count(node_cpu_seconds_total{mode="idle"})',
                    "{{mode}}",
                ),
            ],
            "percent",
            {"min": 0, "max": 100},
        ),
        ts(
            2,
            "Memory usage",
            12,
            0,
            12,
            8,
            [
                ("node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes", "used"),
                ("node_memory_MemTotal_bytes", "total"),
            ],
            "bytes",
        ),
        ts(
            3,
            "Disk usage % by mountpoint",
            0,
            8,
            12,
            8,
            [
                (
                    '100 * (1 - node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs"})',
                    "{{mountpoint}}",
                )
            ],
            "percent",
            {"min": 0, "max": 100},
        ),
        ts(
            4,
            "Network throughput",
            12,
            8,
            12,
            8,
            [
                (
                    'sum by (device) (rate(node_network_receive_bytes_total{device!~"lo|veth.*|br-.*|docker.*"}[2m]))',
                    "rx {{device}}",
                ),
                (
                    '-sum by (device) (rate(node_network_transmit_bytes_total{device!~"lo|veth.*|br-.*|docker.*"}[2m]))',
                    "tx {{device}}",
                ),
            ],
            "Bps",
        ),
        ts(
            5,
            "Load average",
            0,
            16,
            12,
            7,
            [("node_load1", "1m"), ("node_load5", "5m"), ("node_load15", "15m")],
        ),
        ts(
            6,
            "Disk I/O",
            12,
            16,
            12,
            7,
            [
                ("sum(rate(node_disk_read_bytes_total[2m]))", "read"),
                ("-sum(rate(node_disk_written_bytes_total[2m]))", "write"),
            ],
            "Bps",
        ),
    ],
    ["host", "node-exporter"],
)

cont = dash(
    "containers-overview",
    "Containers (cAdvisor)",
    [
        ts(
            1,
            "CPU usage per container (cores)",
            0,
            0,
            12,
            8,
            [('sum by (name) (rate(container_cpu_usage_seconds_total{name!=""}[2m]))', "{{name}}")],
            "short",
        ),
        ts(
            2,
            "Memory working set per container",
            12,
            0,
            12,
            8,
            [('container_memory_working_set_bytes{name!=""}', "{{name}}")],
            "bytes",
        ),
        ts(
            3,
            "Memory usage vs limit (%)",
            0,
            8,
            12,
            8,
            [
                (
                    '100 * container_memory_working_set_bytes{name!=""} / (container_spec_memory_limit_bytes{name!=""} > 0)',
                    "{{name}}",
                )
            ],
            "percent",
            {"min": 0, "max": 100},
        ),
        ts(
            4,
            "Memory limit per container",
            12,
            8,
            12,
            8,
            [('container_spec_memory_limit_bytes{name!=""} > 0', "{{name}}")],
            "bytes",
        ),
        ts(
            5,
            "Network I/O per container",
            0,
            16,
            12,
            7,
            [
                ('sum by (name) (rate(container_network_receive_bytes_total{name!=""}[2m]))', "rx {{name}}"),
                (
                    '-sum by (name) (rate(container_network_transmit_bytes_total{name!=""}[2m]))',
                    "tx {{name}}",
                ),
            ],
            "Bps",
        ),
        logs(6, "Container logs (Loki)", 12, 16, 12, 7, '{container=~".+"}'),
    ],
    ["containers", "cadvisor"],
)

for name, d in (("application", app), ("host", host), ("containers", cont)):
    (OUT / f"{name}.json").write_text(json.dumps(d, indent=2) + "\n")
    print("wrote", name)
