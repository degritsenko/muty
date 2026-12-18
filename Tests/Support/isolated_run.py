"""Start one test process with disposable macOS storage and no inherited SSH agent."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run(command, **kwargs):
    with tempfile.TemporaryDirectory(prefix="muty-case-", dir="/private/tmp") as root:
        home = Path(root)
        for directory in (".ssh", "Library/Preferences", "Library/Application Support"):
            (home / directory).mkdir(mode=0o700, parents=True)
        env = os.environ.copy()
        for key in list(env):
            if key.startswith(("SSH_", "MUTY_ASKPASS_")):
                del env[key]
        # Lifecycle cases use the host Docker context to stop their disposable container.
        if env.get("MUTY_TEST_CONTAINER"):
            env.setdefault("DOCKER_CONFIG", str(Path.home() / ".docker"))
        env.update(HOME=root, CFFIXED_USER_HOME=root, MUTY_TEST_HOME=root)
        return subprocess.run(command, env=env, **kwargs)


if __name__ == "__main__":
    # Allow for setup and the 70-second silent transport loss check.
    timeout = 100 if sys.argv[-1] == "integration.blackhole" else 60
    try:
        sys.exit(run(sys.argv[1:], timeout=timeout).returncode)
    except subprocess.TimeoutExpired:
        sys.exit(f"FAIL {sys.argv[-1]}: timeout after {timeout}s")
