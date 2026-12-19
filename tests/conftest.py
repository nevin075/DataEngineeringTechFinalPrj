"""Shared pytest setup: make the service package importable."""

import sys
from pathlib import Path

SERVICE_DIR = Path(__file__).resolve().parent.parent / "service"
sys.path.insert(0, str(SERVICE_DIR))
