from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parent.parent
source = (root / "ThreeOneOSFive/helpers/LicenseSession.swift").read_text(encoding="utf-8")
model = source.split("// BEGIN LICENSE COUNTDOWN", 1)[1].split("\n", 1)[1].split("// END LICENSE COUNTDOWN", 1)[0]
tests = (root / "tests/LicenseCountdownTests.swift").read_text(encoding="utf-8")
with tempfile.TemporaryDirectory() as folder:
    program = Path(folder) / "CountdownTests.swift"
    program.write_text("import Foundation\n" + model + "\n" + tests)
    subprocess.run(["xcrun", "swift", str(program)], check=True)
