"""Offline checks for the supported Desktop GNB beta pins."""
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from gnb_channels import LOCK, resolve


class ChannelPinsTest(unittest.TestCase):
    @patch.dict(os.environ, {"MYNET_GNB_ROOT": ""})
    def test_public_beta_pairs(self):
        gui = json.loads((LOCK.parent / "releases/gui-rc34/release-lock.json").read_text())
        self.assertEqual(gui["release_packages"], ["mynet-gui"])
        with tempfile.TemporaryDirectory() as workspace:
            root = Path(workspace)
            previous = json.loads((LOCK.parent / "releases/darwin-rc25/release-lock.json").read_text())
            for lock in (json.loads(LOCK.read_text()), gui, previous):
                pins = lock["gnb_channels"]
                pin = pins["beta"]
                self.assertEqual(pin["checkout"], lock["gnb"]["ref"])
                self.assertEqual(pin["version"], lock["gnb"]["version"])
                self.assertEqual(resolve(root, "beta", pin["version"], True, pins=pins)[1:],
                                 (pin["version"], pin["source"]))
                for key in ("source", "checkout", "repo", "scope", "version"):
                    wrong = dict(pin, **{key: "0" * 40})
                    with self.subTest(key=key), self.assertRaises(SystemExit):
                        resolve(root, "beta", "", True, pins={"beta": wrong})
                with self.assertRaises(SystemExit):
                    resolve(root, "stable", "", True, pins=pins)


if __name__ == "__main__":
    unittest.main()
