from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parent.parent
source = (root / "ThreeOneOSFive/App.swift").read_text(encoding="utf-8")
model = source.split("// BEGIN BOUNDED DOWNLOADS", 1)[1].split("// END BOUNDED DOWNLOADS", 1)[0]
tests = (root / "tests/ParallelDownloadsTests.swift").read_text(encoding="utf-8")
with tempfile.TemporaryDirectory() as folder:
    program = Path(folder) / "ParallelDownloadsTests.swift"
    program.write_text("import Foundation\n" + model + "\n" + tests, encoding="utf-8")
    subprocess.run(["xcrun", "swift", str(program)], check=True)
