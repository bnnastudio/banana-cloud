import os
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Settings:
    data: Path = Path(os.getenv("CLOUDPHOTOS_DATA", "./data")).resolve()
    max_upload_bytes: int = int(os.getenv("MAX_UPLOAD_BYTES", str(20 * 1024**3)))
    reserve_bytes: int = int(os.getenv("RESERVE_BYTES", str(256 * 1024**2)))
    session_days: int = int(os.getenv("SESSION_DAYS", "30"))
    require_volume_marker: bool = os.getenv("REQUIRE_STORAGE_MARKER", "false").lower() == "true"

    def prepare(self):
        if self.require_volume_marker and not (self.data / ".cloudphotos-volume").is_file():
            raise RuntimeError("SSD marker missing. Mount the SSD and create .cloudphotos-volume on it first.")
        self.data.mkdir(parents=True, exist_ok=True)
        for folder in ("originals", "previews", "incoming", "files", "file-previews", "streams"):
            (self.data / folder).mkdir(exist_ok=True)


settings = Settings()
