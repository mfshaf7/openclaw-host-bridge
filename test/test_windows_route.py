"""Exercise the exact embedded program without starting WSL or mutating the host."""
import json
from pathlib import Path
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch

monitor = Path(__file__).resolve().parents[1] / 'scripts/platform-core-windows-health.ps1'
program = monitor.read_text().split("$probeProgram = @'\n", 1)[1].split("\n'@", 1)[0]
route = types.ModuleType("route")
exec(compile(program, str(monitor), "exec"), route.__dict__)
IP = "172.20.0.1"
OLD = "172.21.0.1 foo host.docker.internal # keep\n127.0.0.1 localhost\n"


class RouteTests(unittest.TestCase):
    def setUp(self):
        mock = patch.object(route, "run")
        self.run_mock = mock.start()
        self.addCleanup(mock.stop)

    def test_curl_errors(self):
        for code in (6, 7, 28):
            self.run_mock.side_effect = subprocess.CalledProcessError(code, "curl")
            self.assertEqual(route.check("probe"), "wsl-down")
        for code in (1, 22, 126, 127):
            self.run_mock.side_effect = subprocess.CalledProcessError(code, "curl")
            with self.assertRaises(subprocess.CalledProcessError):
                route.check("probe")
        self.run_mock.side_effect = None
        self.run_mock.return_value = '{"message":"success"}'
        with self.assertRaises(ValueError):
            route.request()

    def test_suspended_or_missing_no_exec(self):
        self.run_mock.side_effect = ['{"models":[]}', '', '{"spec":{"replicas":0}}']
        self.assertEqual(route.check("probe"), "healthy")
        self.assertEqual(len(self.run_mock.call_args_list), 3)

    def test_kubernetes_transport_failure(self):
        self.run_mock.side_effect = ['{"models":[]}', subprocess.CalledProcessError(1, "k3s")]
        with self.assertRaises(subprocess.CalledProcessError):
            route.check("repair-dns", IP)
        self.assertEqual(len(self.run_mock.call_args_list), 2)

    def test_running_gateway(self):
        deployment = '{"spec":{"replicas":1},"status":{"readyReplicas":1}}'
        for message, expected in (('200ok', "healthy"), ('000down', "gateway-down")):
            self.run_mock.side_effect = ['{"models":[]}', deployment, message, '']
            self.assertEqual(route.check("probe"), expected)
        for answer in ('', '500ok', 'transport failure'):
            self.run_mock.side_effect = ['{"models":[]}', deployment, answer]
            with self.assertRaises(ValueError):
                route.check("probe")

    def test_ambiguous_route_denies_repair(self):
        for routes in ([], [{"dev":"eth0","gateway":"8.8.8.8"}],
                       [{"dev":"eth0","gateway":IP}] * 2):
            self.run_mock.return_value = json.dumps(routes)
            with self.assertRaises(ValueError):
                route.gateway()
        with patch.object(route, "request", return_value=False), patch.object(route, "gateway", return_value=IP):
            self.assertEqual(route.check("repair-wsl", "172.21.0.1"), "unresolved")

    def test_mixed_names_idempotent(self):
        updated = route.remap(OLD, IP)
        self.assertIn('172.21.0.1 foo # keep\n127.0.0.1 localhost\n', updated)
        self.assertEqual(route.remap(updated, IP), updated)
        self.assertEqual(updated.count("host.docker.internal"), 1)

    def test_hosts_update_and_rollback(self):
        with tempfile.TemporaryDirectory() as directory:
            hosts = Path(directory) / 'hosts'
            hosts.write_text(OLD)
            hosts.chmod(0o644)
            self.run_mock.return_value = IP + ' STREAM host.docker.internal'
            with patch.object(route, 'HOSTS', hosts), patch.object(route, 'request', return_value=False) as request, \
                 patch.object(route, "trusted_hosts", return_value=True):
                with self.assertRaises(ValueError):
                    route.restore_hosts(IP, True)
                self.assertEqual(hosts.read_text(), OLD)
                request.return_value = True
                self.assertEqual(route.restore_hosts(IP, True), "hosts-updated")
                self.assertEqual(hosts.read_text(), route.remap(OLD, IP))
                self.assertEqual(route.restore_hosts(IP, False), "forward-down")
                self.assertEqual(list(Path(directory).iterdir()), [hosts])

    def test_no_patch_empty_or_current_dns(self):
        for value in ('', route.remap(OLD, IP)):
            self.run_mock.return_value = json.dumps({'data':{'NodeHosts':value}})
            self.run_mock.reset_mock()
            if value:
                self.assertEqual(route.restore_dns(IP), "unresolved")
            else:
                with self.assertRaises(ValueError):
                    route.restore_dns(IP)
            self.assertEqual(self.run_mock.call_count, 1)

    def test_scoped_patch_resource_version(self):
        self.run_mock.side_effect = [json.dumps({'metadata': {'resourceVersion':'8'},
                                                 'data': {'NodeHosts':OLD, 'Corefile':'untouched'}}), '']
        self.assertEqual(route.restore_dns(IP), "dns-updated")
        payload = json.loads(self.run_mock.call_args.args[-1])
        self.assertEqual(payload, {"metadata":{"resourceVersion":"8"},
                                   "data":{"NodeHosts":route.remap(OLD, IP)}})


if __name__ == '__main__':
    unittest.main()
