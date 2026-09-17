"""Make `python manage.py test` run the pytest suite.

The suite uses pytest fixtures and needs `config.settings_test` (in-memory
channel layer and cache). manage.py has already configured Django with
`config.settings`, so pytest runs in a fresh subprocess.
"""

import os
import subprocess
import sys
from pathlib import Path

BACKEND_DIR = Path(__file__).resolve().parent.parent


class PytestTestRunner:
    def __init__(self, verbosity=1, failfast=False, keepdb=False, **kwargs):
        self.verbosity = verbosity
        self.failfast = failfast
        self.keepdb = keepdb

    @classmethod
    def add_arguments(cls, parser):
        parser.add_argument("--keepdb", action="store_true", help="Preserve the test database between runs.")

    def run_tests(self, test_labels, **kwargs):
        argv = [sys.executable, "-m", "pytest"]
        if self.verbosity == 0:
            argv.append("--quiet")
        elif self.verbosity >= 2:
            argv.append("--verbose")
        if self.failfast:
            argv.append("--exitfirst")
        if self.keepdb:
            argv.append("--reuse-db")
        argv.extend(test_labels)
        env = {**os.environ, "DJANGO_SETTINGS_MODULE": "config.settings_test"}
        return subprocess.call(argv, cwd=BACKEND_DIR, env=env)
