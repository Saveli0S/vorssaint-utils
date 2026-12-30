# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Vorssaint

from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


BACKEND = Path(__file__).resolve().parents[1] / "Resources" / "servers.py"
PROJECT = str(BACKEND.parent.parent)
WORKTREE = "/private/tmp/prism-ui-22536-dev"


class DevServersInventoryTests(unittest.TestCase):
    def setUp(self):
        self.inventory = runpy.run_path(str(BACKEND))["inventory"]
        self.state = {"projects": [{"path": PROJECT}], "runs": []}
        self.processes = {}
        self.root_processes = {}
        self.sockets = {}
        self.dirs = {}
        self.root_listeners = set()
        self.https_reachable = False
        self.endpoints = {}

    def process(self, pid, parent, group, cmd, path, port=None):
        self.processes[pid] = (parent, group, f"stamp-{pid}", cmd)
        self.dirs[pid] = path
        if port is not None:
            self.sockets[pid] = {"name": "node", "ports": {port}}

    def prism_run(self, pid, port):
        self.process(pid, 1, pid, "node start.js --startWidget", WORKTREE, port)
        self.process(pid + 1, pid, pid, "node concurrently npx webpack --watch && npx webpack-dev-server", WORKTREE)
        self.process(pid + 2, pid + 1, pid, "npm exec webpack --watch --mode=development", WORKTREE)
        self.process(pid + 3, pid + 2, pid, "webpack", WORKTREE)

    def rows(self):
        with patch.dict(self.inventory.__globals__, {
            "process_table": lambda uid=None: self.root_processes if uid == 0 else self.processes,
            "listeners": lambda: self.sockets,
            "cwds": lambda _: self.dirs,
            "trees": lambda _: {"main": PROJECT, "EPMDMTMPRM-22536": WORKTREE},
            "dc_https_listeners": lambda: self.root_listeners,
            "dc_https_reachable": lambda: self.https_reachable,
            "http_endpoint": self.endpoints.get,
        }), patch("os.getuid", return_value=501):
            return self.inventory(self.state)

    def test_discovers_custom_dev_script_and_http_port_without_saved_project(self):
        self.state["projects"] = []
        self.process(100, 1, 100, "npm run dev", PROJECT)
        self.process(101, 100, 100, "node server/index.mjs --dev", PROJECT, 4317)
        self.sockets[101]["ports"].add(24678)
        self.endpoints[4317] = (4317, "http", True)
        row, = self.rows()
        self.assertEqual((row["project"], row["port"], row["scheme"]), (PROJECT, 4317, "http"))
        self.assertEqual(self.state["projects"], [])

        self.endpoints[24678] = (24678, "http", True)
        row, = self.rows()
        self.assertIsNone(row["port"])

    def test_ignores_background_runtime_and_mcp_from_same_checkout(self):
        self.state["projects"] = []
        self.process(100, 1, 100, "node server/index.mjs", PROJECT, 4317)
        self.process(101, 1, 101, "node playwright-mcp --dev", PROJECT, 7001)
        self.endpoints[4317] = (4317, "http", True)
        self.endpoints[7001] = (7001, "http", True)
        self.assertEqual(self.rows(), [])

    def test_discovers_renamed_webpack_with_dev_launcher_and_http_listener(self):
        self.state["projects"] = []
        self.process(100, 1, 100, "npm run dev --config webpack.cjs", PROJECT)
        self.process(101, 100, 100, "webpack   ", PROJECT, 3000)
        self.process(102, 1, 102, "webpack", PROJECT, 3001)
        self.endpoints[3001] = (3001, "http", True)
        self.assertEqual(self.rows(), [])
        self.endpoints[3000] = (3000, "http", True)
        row, = self.rows()
        self.assertEqual((row["project"], row["pid"], row["port"]), (PROJECT, 101, 3000))

    def test_detects_privileged_prism_https_only_for_registered_checkout(self):
        for pid, path in [(100, WORKTREE), (200, WORKTREE + "-other"), (300, PROJECT)]:
            self.root_processes[pid] = (
                1, pid, f"stamp-{pid}",
                f"node {path}/node_modules/.bin/cross-env NODE_ENV=development BUILD_PRISM=true node start.js --startWidget"
            )
            self.root_processes[pid + 1] = (pid, pid, "npm", "npm exec webpack-dev-server --hot")
            self.root_processes[pid + 2] = (pid + 1, pid, "webpack", "webpack")
        self.root_listeners = {102, 202, 999}
        row, = self.rows()
        self.assertEqual((row["pid"], row["branch"], row["ports"], row["scheme"]),
                         (102, "EPMDMTMPRM-22536", [443], "https"))
        self.assertFalse(row["managed"])
        self.assertTrue(row["readOnly"])

        self.root_listeners = None
        self.assertEqual(self.rows(), [])
        self.https_reachable = True
        self.assertEqual(self.rows(), [])  # Two registered launches with no socket ownership data.
        del self.root_processes[302]
        self.assertEqual([entry["pid"] for entry in self.rows()], [102])
        self.sockets[500] = {"name": "node", "ports": {443}}
        self.assertEqual(self.rows(), [])

    def test_netstat_parser_matches_only_loopback_tls_listeners_with_pid(self):
        parse = self.inventory.__globals__["dc_https_listeners"]
        sample = """Proto Recv-Q Send-Q Local Address Foreign Address (state) rxbytes txbytes rhiwat lowat process:pid state
tcp4 0 0 127.0.0.1.443 *.* LISTEN 0 0 131072 131072 node:102 00180
tcp6 0 0 ::1.443 *.* LISTEN 0 0 131072 131072 node:103 00180
tcp4 0 0 *.443 *.* LISTEN 0 0 131072 131072 node:104 00180
tcp4 0 0 127.0.0.1.443 *.* ESTABLISHED 0 0 131072 131072 node:105 00180
tcp4 0 0 127.0.0.1.443 *.* LISTEN 0 0 131072 131072 node 00180
"""
        with patch.dict(parse.__globals__, {"output": lambda *args, **kwargs: sample}):
            self.assertEqual(parse(), {102, 103})
        with patch.dict(parse.__globals__, {"output": lambda *args, **kwargs: ""}):
            self.assertIsNone(parse())

    def test_detects_each_prism_watch_process_without_exposing_proxy_ports(self):
        for pid, port in [(100, 57796), (200, 57740), (300, 63849), (400, 50706)]:
            self.prism_run(pid, port)
        rows = self.rows()
        self.assertEqual([row["pid"] for row in rows], [103, 203, 303, 403])
        for row in rows:
            self.assertEqual(row["status"], "Watching files")
            self.assertEqual(row["branch"], "EPMDMTMPRM-22536")
            self.assertEqual(row["project"], PROJECT)
            self.assertEqual(row["ports"], [])

    def test_http_server_replaces_the_watcher_from_the_same_run(self):
        self.prism_run(100, 57796)
        self.prism_run(200, 57740)
        # A dev server can belong to a separate process group within its launcher.
        with TemporaryDirectory() as core:
            self.process(105, 101, 105, "node ./node_modules/.bin/webpack-dev-server --hot", core, 3000)
            rows = self.rows()
        self.assertEqual([(row["pid"], row["status"], row["ports"]) for row in rows],
                         [(105, "Running", [3000]), (203, "Watching files", [])])
        self.assertEqual(rows[0]["project"], PROJECT)

    def test_only_lists_explicit_watchers_from_registered_checkouts(self):
        self.process(100, 1, 100, "webpack --watch --mode development", WORKTREE)
        self.process(200, 1, 200, "webpack", WORKTREE)
        self.process(300, 1, 300, "webpack --watch-options", WORKTREE)
        self.process(400, 1, 400, "webpack --watch", "/private/tmp/other-project")
        self.assertEqual([row["pid"] for row in self.rows()], [100])

    def test_managed_run_does_not_get_a_second_row(self):
        self.prism_run(100, 57796)
        self.state["runs"].append({"id": "managed", "pid": 100, "stamp": "stamp-100"})
        self.assertEqual([row["id"] for row in self.rows()], ["managed"])


if __name__ == "__main__":
    unittest.main()
