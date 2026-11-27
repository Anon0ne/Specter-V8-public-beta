from pathlib import Path
import sys
APP_DIR = Path(sys.executable).resolve().parent if getattr(sys, "frozen", False) else Path(__file__).resolve().parent
# Bundled read-only resources (PyInstaller unpacks to _MEIPASS; source runs from here).
RESOURCE_DIR = Path(getattr(sys, "_MEIPASS", Path(__file__).resolve().parent))
