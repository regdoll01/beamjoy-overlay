import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SERVER = ROOT / "BeamJoyServer"
CLIENT = ROOT / "BeamJoyClient/lua/ge/extensions"
# Files supplied by the pinned BeamJoy-Revived base.
UPSTREAM_SERVER = {"dao_main", "services_core", "services_players"}


def dependencies(path):
    source = re.sub(r"--[^\n]*", "", path.read_text(encoding="utf-8"))
    match = re.search(r"\bdependencies\s*=\s*\{([^}]+)\}", source)
    return re.findall(r'"([^"]+)"', match[1]) if match else []


def module_name(path, root):
    return "_".join(path.relative_to(root).with_suffix("").parts)


class AvalancheLoadersTest(unittest.TestCase):
    def test_beammp_dependencies(self):
        self.assert_registered(SERVER, SERVER / "BeamJoyServer.lua", UPSTREAM_SERVER,
                               "services/avalancheGrid.lua", "services_avalanchePropPool")

    def test_ge_dependencies(self):
        self.assert_registered(CLIENT, CLIENT / "beamjoy/main.lua", set(),
                               "beamjoy/avalancheRunner.lua", "beamjoy_avalanchePropPool")

    def assert_registered(self, root, entry, upstream, facade, prop_pool):
        registered = dependencies(entry)
        modules = {module_name(path, root): path for path in root.rglob("avalanche*.lua")}
        self.assertIn(prop_pool, modules)
        self.assertIn(prop_pool, dependencies(root / facade))
        for name, path in modules.items():
            with self.subTest(module=name):
                self.assertEqual(registered.count(name), 1)
                declared = dependencies(path)
                source = path.read_text(encoding="utf-8")
                for required in re.findall(r'\brequire\("([^"]+/avalanche\w*)"\)', source):
                    required = required.removeprefix("ge/extensions/")
                    self.assertIn(required.replace("/", "_"), declared)
                for dependency in declared:
                    if dependency not in upstream:
                        dep_path = root.joinpath(*dependency.split("_")).with_suffix(".lua")
                        self.assertTrue(dep_path.is_file(), dependency)
                    if dependency in modules:
                        self.assertLess(registered.index(dependency), registered.index(name))

        for name in registered:
            if name.split("_")[-1].startswith("avalanche"):
                self.assertIn(name, modules)
