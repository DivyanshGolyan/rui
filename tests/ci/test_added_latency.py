import unittest
from pathlib import Path

import added_latency


class ProxyArgvTest(unittest.TestCase):
    DP = Path("/work/delayproxy")

    def test_proxy_argv_is_not_pinned_without_cpus(self):
        self.assertEqual([str(self.DP), "127.0.0.1:4000", "127.0.0.1:3307", "2000"],
                         added_latency.proxy_argv(self.DP, 4000, "127.0.0.1", 3307, 2000))

    def test_proxy_argv_is_pinned_with_taskset(self):
        self.assertEqual(["taskset", "-c", "8-9", str(self.DP), "127.0.0.1:4000", "127.0.0.1:3307", "2000"],
                         added_latency.proxy_argv(self.DP, 4000, "127.0.0.1", 3307, 2000, cpus="8-9"))

    def test_proxy_argv_uses_the_given_target_host(self):
        argv = added_latency.proxy_argv(self.DP, 4000, "db.internal", 3307, 0)
        self.assertEqual("db.internal:3307", argv[-2])
        self.assertEqual("0", argv[-1])


class ProxiedUrlTest(unittest.TestCase):
    CA = "/work/mysql-x/mysql-abc/certs/server.crt"

    def test_credentials_path_and_ssl_ca_survive_for_local_and_remote_upstreams(self):
        for upstream in ("127.0.0.1:3307", "db.internal:3306"):
            with self.subTest(upstream=upstream):
                url = f"mysql://root:pw@{upstream}/?ssl-ca={self.CA}"
                self.assertEqual(f"mysql://root:pw@127.0.0.1:4000/?ssl-ca={self.CA}",
                                 added_latency.proxied_url(url, 4000))

    def test_quoted_ca_path_is_kept_verbatim(self):
        url = "mysql://root:abc123@127.0.0.1:3307/?ssl-ca=/work/my%20dir/server.crt"
        self.assertEqual("mysql://root:abc123@127.0.0.1:4000/?ssl-ca=/work/my%20dir/server.crt",
                         added_latency.proxied_url(url, 4000))

    def test_rejects_non_mysql_or_portless_urls(self):
        for bad in ("http://127.0.0.1:3307/", "mysql://root:abc123@127.0.0.1/?ssl-ca=x", "not a url"):
            with self.subTest(url=bad), self.assertRaises(ValueError):
                added_latency.proxied_url(bad, 4000)


if __name__ == "__main__":
    unittest.main()
